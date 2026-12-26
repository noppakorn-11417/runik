package all_of_odin

import "../../../runik"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:slice"
import "core:strconv"
import "core:strings"

MOST :: 3
TOP :: 100.0
STEP :: 3
HOUR :: 60 * 60 * 1_000_000
DAY :: 24 * HOUR

Word :: struct {
	text:  string,
	count: int,
}

is_late :: proc(caps: ^Items_Caps, item: Item) -> bool {
	until, given := item.until.?
	return given && caps.now - until > DAY && item.kind != .bread
}

items :: proc(caps: ^Items_Caps, input: Items_Request) -> ([]Item, Items_Error) {
	kind := input.kind.? or_else .tea
	limit := int(input.limit.? or_else MOST)
	open := input.open.? or_else true
	log.debugf("item %d with %d names", i64(input.id), len(input.names))

	item, found := runik.read(&caps.items, input.id)
	if !found {
		if input.id != 0 {
			log.warnf("nobody made item %d", i64(input.id))
			return {}, Not_Found{fmt.aprintf("no item %d", i64(input.id))}
		}
		item = runik.create(&caps.items, Item{kind = kind, name = "new " + "item", price = 1.5, until = caps.now, open = true})
	} else if !item.open || (item.kind == .milk && !open) {
		return {}, Closed{"it is closed"}
	}

	words: [dynamic]Word
	names: for name in input.names {
		for &word in words {
			if word.text == name {
				word.count += 1
				continue names
			}
		}
		if len(name) > 2 && !strings.has_prefix(name, "x") {
			append(&words, Word{name, 1})
		}
	}
	slice.sort_by(words[:], proc(a, b: Word) -> bool {
		if a.count != b.count {
			return a.count > b.count
		}
		return a.text < b.text
	})
	texts := make([dynamic]string)
	for i := 0; i < len(words) && i < limit; i += 1 {
		append(&texts, words[i].text)
	}
	rest := texts[1:] if len(texts) > 1 else texts[:]

	switch kind {
	case .tea:
		item.name = strings.join(rest, ", ")
	case .milk, .bread:
		item.count += i32(len(rest)) * 2
	}
	switch {
	case is_late(caps, item):
		item.open = false
		fallthrough
	case item.count >= 4:
		item.price = item.price / 2 - 0.25
	}
	runik.update(&caps.items, item)

	if after, given := input.after.?; given && after <= item.id {
		for old in runik.find(&caps.items, "open", false, after = after, limit = limit, newest = true) {
			runik.drop(&caps.items, old.id)
		}
	}
	return runik.find(&caps.items, limit = limit), nil
}

number_in :: proc(text: string) -> (value: int, ok: bool) {
	first := strings.trim_space(text)
	value = strconv.parse_int(first) or_return
	return value * 10, value > -5
}

// The body after `do` and the clauses of a type switch have nothing in them to make wrong. A story has to go there.
Parsed :: union {
	int,
	string,
}

parsed_of :: proc(text: string) -> Parsed {
	if value, ok := number_in(text); ok do return value
	return text
}

value_of :: proc(parsed: Parsed, otherwise: int) -> int {
	switch value in parsed {
	case int:
		return value
	case string:
		return otherwise
	}
	return otherwise
}

numbers :: proc(caps: ^Numbers_Caps, input: Numbers_Request) -> (answer: Numbers_Answer) {
	answer.small = input.small
	if input.size >= 0 && 3 > input.small {
		answer.small -= 1
	}
	answer.size = input.size << 2 | 1
	EXTRA :: 0.5
	answer.price = f64(input.size) * input.price * 3 + EXTRA
	if answer.price > TOP || // the most there is
	   (input.small <= 0 && // or nothing at all
			   input.price != 2) {
		answer.price = TOP
	}

	parsed: [dynamic]int
	for text in input.texts {
		append(&parsed, value_of(parsed_of(text), 7))
	}
	doubled :: proc(value: int) -> int {
		return value * 2 if value < -STEP else value
	}
	#reverse for text in input.texts {
		append(&parsed, doubled(number_in(text) or_continue))
	}
	for text in input.texts {
		value := number_in(text) or_break
		append(&parsed, -value)
	}
	answer.parsed = parsed[:]

	for row, i in input.matrix_ {
		for j in 0 ..< len(row) {
			answer.sum += row[j] if i == j else 0
		}
	}
	for round in 1 ..= STEP {
		answer.sum += i32(round)
	}
	for {
		answer.text = strings.concatenate({answer.text, "x"})
		if len(answer.text) == int(input.size % 3) + 1 {
			break
		}
	}
	return
}

Trait :: enum {
	open,
	milky,
}

Tally :: bit_field u32 {
	notes: int | 16,
	words: int | 16,
}

traits_of :: proc(item: Item) -> (traits: bit_set[Trait]) {
	if item.open {
		traits += {.open}
	}
	if item.kind == .milk {
		traits += {.milky}
	}
	return
}

is_small :: proc(count: int) -> bool {
	return count < 10
}

// parts_of reads a note such as "tea=3".
parts_of :: proc(text: string) -> (name: string, count: int, ok: bool) {
	parts := strings.split(text, "=")
	if len(parts) != 2 {
		return
	}
	count = strconv.parse_int(parts[1]) or_return
	is_small(count) or_return
	return parts[0], count, true
}

word_in :: proc(text: string) -> (word: Word, ok: bool) {
	word.text, word.count = parts_of(text) or_return
	return word, true
}

// The dice are thrown before the first question and after the last. In the sandbox the handler starts again
// after each of them, and gets the same numbers every time.
merge :: proc(caps: ^Merge_Caps, input: Merge_Request) -> (answer: Merge_Answer, err: Merge_Error) {
	dice := make([dynamic]int)
	append(&dice, 1 + rand.int_max(6))
	item := runik.read(&caps.items, input.id, Not_Found{"no such item"}) or_return
	if traits := traits_of(item); .milky in traits && .open not_in traits {
		log.errorf("the milk of item %d is gone", i64(item.id))
		return {}, Closed{"the milk is gone"}
	}
	for id in input.others {
		runik.exists(&caps.items, id, Not_Found{"no such item next to it"}) or_return
	}
	answer.name = "" if runik.exists(&caps.items, item.id + 1) else item.name

	tally: Tally
	words: #soa[dynamic]Word
	for text in input.notes {
		defer tally.notes += 1
		append(&words, word_in(text) or_continue)
	}
	tally.words = len(words)
	counts: map[string]int
	for word in words {
		counts[word.text] += word.count
	}
	sums := make([]int, len(input.names))
	for name, i in input.names {
		sums[i] = counts[name] if name in counts else -1
	}
	answer.sums, answer.notes, answer.words = sums, tally.notes, tally.words

	if rand.float64() < 0.5 {
		append(&dice, 1 + rand.int_max(6))
	}
	answer.dice = dice[:]
	names := slice.clone(input.names)
	rand.shuffle(names)
	answer.pick = rand.choice(names)
	log.infof("item %d threw %v and picked %q", i64(item.id), answer.dice, answer.pick)
	return
}

// In a loop like this the copy with the mistakes in it takes many times the work, and more than a request may
// do. A mistake that changes nothing must not be stopped for that.
sum :: proc(caps: ^Sum_Caps, input: Sum_Request) -> (answer: Sum_Answer) {
	for i := 0; i < input.count; i += 1 {
		answer.sum = (answer.sum * 31 + i) % 1_000_003
		if answer.sum < 0 {
			answer.sum = 0
		}
	}
	return
}

// SQL is made wrong as well, one word at a time.
cheap :: proc(caps: ^Cheap_Caps, input: Cheap_Request) -> []string {
	return runik.query(&caps.sql, #load("queries/cheap.sql", string), string, input.below, input.limit)
}

count :: proc(caps: ^Count_Caps, input: Count_Request) -> (answer: Count_Answer) {
	answer.count, _ = runik.query_one(&caps.sql, #load("queries/count.sql", string), i64, nil, input.upto)
	return
}

// crates makes all of its rows with one question.
crates :: proc(caps: ^Crates_Caps, input: Crates_Request) -> []Crate {
	made := make([]Crate, len(input.names))
	for name, i in input.names {
		made[i] = {name = name, label = input.label}
	}
	runik.create_many(&caps.crates, made)
	return made
}

// few is a step before count, and told one after it.
few :: proc(caps: ^Few_Caps, input: Count_Request) -> Few_Error {
	if input.upto > MOST {
		return Closed{"that is too many"}
	}
	return nil
}

told :: proc(caps: ^Told_Caps, input: Told_Request) {
	log.infof("%d is what %s gave", input.answer.count, caps.operation)
}
