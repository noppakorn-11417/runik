package hello

import "../../runik"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

hello_greet :: proc(caps: ^Hello_Greet_Caps, input: Hello_Greet_Request) -> (Greeting, Hello_Greet_Error) {
	if len(input.name) > 1 && strings.to_upper(input.name) == input.name {
		return {}, Too_Loud{"not so loud"}
	}
	return {text = fmt.aprintf("hello, %s", input.name), at = caps.now}, nil
}

hello_sum :: proc(caps: ^Hello_Sum_Caps, input: Hello_Sum_Request) -> (total: Total) {
	for number in input.numbers {
		total.sum += number
	}
	total.count = i32(len(input.numbers))
	return
}

hello_languages :: proc(caps: ^Hello_Languages_Caps, input: Hello_Languages_Request) -> []Language {
	return runik.find(&caps.languages, limit = int(input.limit))
}

hello_count :: proc(caps: ^Hello_Count_Caps, input: Hello_Count_Request) -> (counted: Counted, err: Hello_Count_Error) {
	texts := make([dynamic]Counted_Text)
	if strings.trim_space(input.text) != "" {
		append(&texts, count_words("your text", input.text, input.is_long))
	}
	for file in input.files {
		name, text := file.filename.? or_else "a file", string(file.contents)
		if !utf8.valid_string(text) {
			return {}, No_Text{fmt.aprintf("%s is no text", name)}
		}
		append(&texts, count_words(name, text, input.is_long))
	}
	if len(texts) == 0 {
		return {}, No_Text{"there is nothing to count"}
	}
	for text in texts {
		counted.words += text.words
	}
	counted.texts = texts[:]
	return
}

count_words :: proc(name, text: string, is_long: bool) -> (counted: Counted_Text) {
	counted.name = name
	longest: string
	for word in strings.fields(text) {
		counted.words += 1
		if utf8.rune_count_in_string(word) > utf8.rune_count_in_string(longest) {
			longest = word
		}
	}
	if is_long && counted.words > 0 {
		counted.longest = longest
	}
	return
}
