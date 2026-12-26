// What the router has to answer, whatever way it finds a route. The .tsv files here have the cases. Most of them come
// from others: from the tests of three routers that many services run on, from the routes of real services, and from the
// tests of the URL standards. LICENSES says whose they are. numbers.tsv and paths.tsv are our own.
//
// A line of a file has one tab between its columns, and is one of these:
//
//	app	where it comes from			a new app, without a route
//	route	GET /notes/:id	i64			a route of it, with the types of its parameters when they are not all texts
//	ask	GET /notes/5	GET /notes/:id	{"id":5}	this request goes to this route, and its handler gets this
//	ask	PUT /notes/5	405	GET, HEAD, OPTIONS	or it gets this status, and with a 405 the methods in Allow. So does an OPTIONS, with a 200
//	add	GET /notes/:key	refused			with this route as well the app does not open. When it `opens`, the route stays
//
// What comes behind that is for the reader: what the other router does here, when that is something else.
//
// Then every app gets requests that are made up from its routes, and each answer has to be the one of `the_rule`, which
// is SPEC.md in as few words as it takes. A way to find a route that looks at less than all of them passes only when
// nobody can tell the difference.
package router_suite

import runik ".."
import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

CASES := #load_directory(".")

// Line is a route as a file has it.
Line :: struct {
	pattern: string,
	types:   string,
}

// Answer is what a request comes to, in the words of a file.
Answer :: struct {
	what: string, // a route, or a status
	more: string, // what its handler got, or the methods in Allow
}

// Also is called when an app has all its routes, with the place of the app among those of all files. A router that is
// made for one app gets in here.
Also :: proc(app: ^runik.App, number: int)

@(test)
every_request_goes_where_it_should :: proc(t: ^testing.T) {
	run(t)
}

@(test)
made_up_requests_go_where_the_rule_says :: proc(t: ^testing.T) {
	compare(t, files(), 60)
}

@(test)
made_up_routes_follow_the_rule_too :: proc(t: ^testing.T) {
	compare(t, {made_up_apps(200)}, 60)
}

@(test)
a_path_may_be_long :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	context.allocator = in_arena(&arena)
	context.temp_allocator = context.allocator
	defer mem.dynamic_arena_destroy(&arena)
	lines := []Line{{"GET /notes/:id", ""}, {"GET /numbers/:id", "i64"}, {"GET /:a/:b/:c", ""}}
	app, problem := opened(lines, nil, 0)
	defer shut(&app)
	testing.expect_value(t, problem, "")
	for size in ([]int{1, 15, 16, 17, 255, 256, 65_535, 65_536, 70_000, 200_000}) {
		value := strings.repeat("5", size)
		expect_answer(t, app, lines, fmt.tprintf("GET /notes/%s", value))
		expect_answer(t, app, lines, fmt.tprintf("GET /%s/%s/%s", value, value, value))
		expect_answer(t, app, lines, fmt.tprintf("GET /numbers/%s", value))
		expect_answer(t, app, lines, fmt.tprintf("GET /notes/5%s", strings.repeat("/", size)))
		expect_answer(t, app, lines, fmt.tprintf("GET /%s", value))
	}
}

files :: proc() -> []string {
	texts := make([dynamic]string, context.temp_allocator)
	for file in CASES {
		if strings.has_suffix(file.name, ".tsv") {
			append(&texts, string(file.data))
		}
	}
	return texts[:]
}

in_arena :: proc(arena: ^mem.Dynamic_Arena) -> mem.Allocator {
	mem.dynamic_arena_init(arena)
	return mem.dynamic_arena_allocator(arena)
}

// ---- the cases of the files

// run asks everything that the files ask.
run :: proc(t: ^testing.T, also: Also = nil) {
	arena: mem.Dynamic_Arena
	context.allocator = in_arena(&arena)
	context.temp_allocator = context.allocator
	defer mem.dynamic_arena_destroy(&arena)
	asked, number := 0, -1
	for file in CASES {
		if !strings.has_suffix(file.name, ".tsv") {
			continue
		}
		lines: [dynamic]Line
		app: ^runik.App
		text, at := string(file.data), 0
		for line in strings.split_lines_iterator(&text) {
			at += 1
			if line == "" || strings.has_prefix(line, "#") {
				continue
			}
			columns := strings.split(strings.concatenate({line, "\t\t\t"}), "\t") // so that the last ones may be missing
			switch columns[0] {
			case "app":
				shut(&app)
				clear(&lines)
				number += 1
			case "route":
				append(&lines, Line{columns[1], columns[2]})
			case "ask":
				if app == nil {
					problem: string
					app, problem = opened(lines[:], also, number)
					if !testing.expectf(t, problem == "", "%s:%d: the app of this request does not open: %s", file.name, at, problem) {
						return
					}
				}
				got, want := ask(app, lines[:], columns[1]), Answer{columns[2], columns[3]}
				testing.expectf(t, same(got, want), "%s:%d: %s: wanted %s %s, got %s %s", file.name, at, columns[1], want.what, want.more, got.what, got.more)
				asked += 1
			case "add":
				append(&lines, Line{columns[1], ""})
				with, problem := opened(lines[:], nil, 0)
				got := "opens" if problem == "" else "refused"
				testing.expectf(t, got == columns[2], "%s:%d: %s: wanted %s, got %s %s", file.name, at, columns[1], columns[2], got, problem)
				if problem != "" {
					pop(&lines)
				}
				shut(&with)
				asked += 1
			case:
				testing.expectf(t, false, "%s:%d: nobody knows what %q is", file.name, at, columns[0])
			}
		}
		shut(&app)
	}
	testing.expectf(t, asked > 1000, "only %d cases were found", asked)
}

ask :: proc(app: ^runik.App, lines: []Line, request: string) -> Answer {
	method, _, target := strings.partition(request, " ")
	out, r := runik.call(app, method, target, "")
	switch {
	case out.allow != "":
		return {fmt.tprint(out.status), out.allow}
	case out.status != 200 || r == nil:
		return {fmt.tprint(out.status), "-"}
	}
	// The parameters have their own names again, and a field that the route does not have is left out.
	line := lines[r.number]
	got, _ := json.parse_string(out.response, parse_integers = true)
	values: [dynamic]string
	for part in parts_of(line.pattern) {
		if name, is_param := param(part); is_param {
			text, _ := json.marshal(got.(json.Object)[FIELDS[len(values)]])
			append(&values, fmt.tprintf(`"%s":%s`, name, string(text)))
		}
	}
	return {line.pattern, fmt.tprintf("{{%s}}", strings.join(values[:], ","))}
}

@(private)
same :: proc(got, want: Answer) -> bool {
	if got.what != want.what {
		return false
	}
	if got.more == want.more || !strings.has_prefix(want.more, "{") {
		return got.more == want.more
	}
	// A character can be written as it is, or as \u and four digits.
	left, left_err := json.parse_string(got.more, parse_integers = true)
	right, right_err := json.parse_string(want.more, parse_integers = true)
	if left_err != nil || right_err != nil || len(left.(json.Object)) != len(right.(json.Object)) {
		return false
	}
	for name, value in left.(json.Object) {
		if fmt.tprint(value) != fmt.tprint(right.(json.Object)[name]) {
			return false
		}
	}
	return true
}

@(private)
parts_of :: proc(pattern: string) -> []string {
	_, _, path := strings.partition(pattern, " ")
	return strings.split(path, "/")
}

@(private)
param :: proc(part: string) -> (name: string, is_param: bool) {
	if strings.has_prefix(part, ":") && len(part) > 1 {
		return part[1:], true
	}
	return "", false
}

// ---- the rule, and requests that nobody wrote down

// the_rule is what SPEC.md says about a request without a body: of the routes with as many parts as the path, where each
// fixed part is the same and each parameter has something in it, the one whose fixed parts come first.
@(private)
the_rule :: proc(lines: []Line, method, target: string) -> Answer {
	path, _, query := strings.partition(target, "?")
	parts := strings.split(path, "/")
	best, any_method := -1, -1
	for line, i in lines {
		if !fits(line, parts) {
			continue
		}
		if strings.has_prefix(line.pattern, fmt.tprintf("%s ", method)) && (best < 0 || comes_first(line, lines[best])) {
			best = i
		}
		if any_method < 0 || comes_first(line, lines[any_method]) {
			any_method = i
		}
	}
	if best < 0 && any_method < 0 {
		return {"404", "-"}
	}
	if best < 0 {
		methods: [dynamic]string
		for line in lines {
			other, _, _ := strings.partition(line.pattern, " ")
			if fits(line, parts) && !comes_first(lines[any_method], line) && !contains(methods[:], other) {
				append(&methods, other)
				if other == "GET" {
					append(&methods, "HEAD")
				}
			}
		}
		if !contains(methods[:], "OPTIONS") {
			append(&methods, "OPTIONS")
		}
		return {"200" if method == "OPTIONS" else "405", strings.join(methods[:], ", ")}
	}
	names, values: [dynamic]string
	types := strings.split(lines[best].types, " ")
	for part, i in parts_of(lines[best].pattern) {
		if name, is_param := param(part); is_param {
			if contains(names[:], name) {
				return {"400", "-"} // a field takes one value
			}
			value, ok := value_of(parts[i], types[len(values)] if lines[best].types != "" else "text")
			if !ok {
				return {"400", "-"}
			}
			append(&names, name)
			append(&values, fmt.tprintf(`"%s":%s`, name, value))
		}
	}
	if strings.trim(query, "&") != "" {
		return {"400", "-"} // no route here takes a field from the query
	}
	return {lines[best].pattern, fmt.tprintf("{{%s}}", strings.join(values[:], ","))}
}

@(private)
fits :: proc(line: Line, parts: []string) -> bool {
	mine := parts_of(line.pattern)
	for part, i in mine {
		if _, is_param := param(part); len(mine) != len(parts) || is_param && parts[i] == "" || !is_param && parts[i] != part {
			return false
		}
	}
	return true
}

// comes_first tells which of two routes for the same path has a fixed part where the other has a parameter.
@(private)
comes_first :: proc(a, b: Line) -> bool {
	rights := parts_of(b.pattern)
	for left, i in parts_of(a.pattern) {
		_, left_is_param := param(left)
		_, right_is_param := param(rights[i])
		if left_is_param != right_is_param {
			return right_is_param
		}
	}
	return false
}

@(private)
contains :: proc(list: []string, text: string) -> bool {
	for one in list {
		if one == text {
			return true
		}
	}
	return false
}

// value_of is what a handler gets for a part of the path, as JSON.
@(private)
value_of :: proc(part, type: string) -> (value: string, ok: bool) {
	bytes: [dynamic]byte
	for i := 0; i < len(part); i += 1 {
		if part[i] != '%' {
			append(&bytes, part[i])
			continue
		}
		if strings.has_prefix(part[i + 1:], "%") { // no standard has this, but net.percent_decode of Odin does
			append(&bytes, '%')
			i += 1
			continue
		}
		HEX :: "0123456789abcdef0123456789ABCDEF"
		if i + 2 >= len(part) {
			return "", false
		}
		high, low := strings.index_byte(HEX, part[i + 1]), strings.index_byte(HEX, part[i + 2])
		if high < 0 || low < 0 {
			return "", false
		}
		append(&bytes, byte(high % 16 * 16 + low % 16))
		i += 2
	}
	text := string(bytes[:])
	switch type {
	case "text":
		if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {
			return "", false
		}
		quoted, _ := json.marshal(text)
		return string(quoted), true
	case "bool":
		return text, text == "true" || text == "false"
	}
	digits := strings.trim_prefix(text, "-")
	if digits == "" || len(digits) > 20 || digits[0] == '0' && len(digits) > 1 {
		return "", false
	}
	number: i128
	for c in transmute([]byte)digits {
		if c < '0' || c > '9' {
			return "", false
		}
		number = number * 10 + i128(c - '0')
	}
	number = -number if text[0] == '-' else number
	bits: uint = 31 if type == "i32" else 63
	return fmt.tprint(number), number >= -(i128(1) << bits) && number < i128(1) << bits
}

// compare asks every app of some files what nobody wrote down, and compares the answer with the one of the rule.
compare :: proc(t: ^testing.T, texts: []string, each: int, also: Also = nil) {
	number, found, refused, others := -1, 0, 0, 0
	for text in texts {
		rest := text
		for {
			_, _, behind := strings.partition(rest, "\napp\t")
			if behind == "" {
				break
			}
			rest = behind
			number += 1
			arena: mem.Dynamic_Arena
			context.allocator = in_arena(&arena)
			context.temp_allocator = context.allocator
			defer mem.dynamic_arena_destroy(&arena)

			lines: [dynamic]Line
			mine, _, _ := strings.partition(behind, "\napp\t")
			for line in strings.split_lines_iterator(&mine) {
				if columns := strings.split(line, "\t"); columns[0] == "route" {
					append(&lines, Line{columns[1], columns[2] if len(columns) > 2 else ""})
				}
			}
			if len(lines) == 0 {
				continue
			}
			app, problem := opened(lines[:], also, number)
			defer shut(&app)
			if !testing.expectf(t, problem == "", "an app does not open: %s", problem) {
				return
			}
			for _ in 0 ..< each {
				answer := expect_answer(t, app, lines[:], made_up_request(lines[:]))
				found += int(strings.has_suffix(answer.more, "}"))
				refused += int(answer.what == "404")
				others += int(answer.what == "405")
			}
		}
	}
	testing.expectf(t, found > 1000 && refused > 1000 && others > 100, "only %d requests had a route, %d had none, and %d had another method", found, refused, others)
}

expect_answer :: proc(t: ^testing.T, app: ^runik.App, lines: []Line, request: string) -> Answer {
	method, _, target := strings.partition(request, " ")
	got, want := ask(app, lines, request), the_rule(lines, method, target)
	short :: proc(text: string) -> string {
		return text if len(text) < 300 else fmt.tprintf("%s... (%d)", text[:300], len(text))
	}
	testing.expectf(t, same(got, want), "%s: the rule says %s %s, and the router %s %s. The routes are %v", short(request), want.what, short(want.more), got.what, short(got.more), lines)
	return want
}

// What a parameter may get, and what comes close to it.
@(private)
VALUES := [?]string{"5", "0", "-1", "00", "05", "-0", "12345678", "123456789012345678", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "-9223372036854775809", "2147483647", "2147483648", "x", "true", "a.b", ".", "..", "%2e%2E", "%2F", "a%2fb", "%35", "%E0%B8%84", "%ff", "%zz", "%4", "%", "%00", "+", "-", ":id", "a-text-that-is-longer-than-sixteen", "1.0", "1e3", "5x", "x5", "5%20", ""}

// made_up_request starts from a route, so that it often fits one, or nearly does.
@(private)
made_up_request :: proc(lines: []Line) -> string {
	METHODS :: []string{"GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "get", ""}
	method, _, _ := strings.partition(rand.choice(lines).pattern, " ")
	if rand.int_max(8) == 0 {
		method = rand.choice(METHODS)
	}
	parts: [dynamic]string
	append(&parts, ..parts_of(rand.choice(lines).pattern))
	others := parts_of(rand.choice(lines).pattern)
	for &part in parts[1:] {
		_, is_param := param(part)
		if is_param || rand.int_max(12) == 0 {
			// A fixed part of another route is a value as well.
			part = rand.choice(others[1:]) if len(others) > 1 && rand.int_max(4) == 0 else rand.choice(VALUES[:])
		}
	}
	switch rand.int_max(16) {
	case 0:
		append(&parts, rand.choice(VALUES[:]))
	case 1:
		append(&parts, "")
	case 2:
		pop(&parts)
	case 3:
		inject_at(&parts, 1 + rand.int_max(len(parts)), "")
	case 4:
		// One letter is another one, is missing, or is there twice.
		if part := &parts[rand.int_max(len(parts))]; part^ != "" {
			at := rand.int_max(len(part))
			switch rand.int_max(4) {
			case 0: part^ = strings.concatenate({part[:at], part[at + 1:]})
			case 1: part^ = strings.concatenate({part[:at], part[at:at + 1], part[at:]})
			case 2: part^ = strings.concatenate({part[:at], "~", part[at + 1:]})
			case 3: part^ = strings.concatenate({part[:at], fmt.tprintf("%%%02X", part[at]), part[at + 1:]})
			}
		}
	}
	target := strings.join(parts[:], "/")
	switch rand.int_max(16) {
	case 0: target = strings.concatenate({target, "?"})
	case 1: target = strings.concatenate({target, "?x=/1/2"})
	case 2: target = strings.concatenate({target, "&x=1"})
	}
	return fmt.tprintf("%s %s", method, target)
}

// made_up_apps makes routes from a few words, so that many of them are nearly the same.
made_up_apps :: proc(count: int) -> string {
	WORDS := [?]string{":a", ":b", "a", "b", "ab", "ba", "items", "itemz", "item", "items-of-more-than-sixteen-letters", "items-of-more-than-sixteen-letterz", ""}
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< count {
		strings.write_string(&b, "\napp\tmade up\n")
		words := WORDS[rand.int_max(4):][:3 + rand.int_max(6)]
		lines := make([dynamic]Line, context.temp_allocator)
		for _ in 0 ..= rand.int_max(24) {
			pattern := strings.builder_make(context.temp_allocator)
			strings.write_string(&pattern, rand.choice([]string{"GET ", "GET ", "POST ", "DELETE "}))
			names := FIELDS
			for i in 0 ..= rand.int_max(4) {
				word := rand.choice(words)
				fmt.sbprintf(&pattern, "/%s%s", ":" if strings.has_prefix(word, ":") else "", names[i] if strings.has_prefix(word, ":") else word)
			}
			line := Line{strings.to_string(pattern), ""}
			is_new := true
			for other in lines {
				is_new &&= !takes_the_same(line, other)
			}
			if is_new {
				append(&lines, line)
				fmt.sbprintfln(&b, "route\t%s", line.pattern)
			}
		}
	}
	return strings.to_string(b)
}

@(private)
takes_the_same :: proc(a, b: Line) -> bool {
	context.allocator = context.temp_allocator
	method, _, _ := strings.partition(a.pattern, " ")
	lefts, rights := parts_of(a.pattern), parts_of(b.pattern)
	if !strings.has_prefix(b.pattern, fmt.tprintf("%s ", method)) || len(lefts) != len(rights) {
		return false
	}
	for left, i in lefts {
		_, left_is_param := param(left)
		_, right_is_param := param(rights[i])
		if left != rights[i] && !(left_is_param && right_is_param) {
			return false
		}
	}
	return true
}

// ---- the app of a case

@(private)
None :: struct {
	now: runik.Time,
}

// A parameter goes into the field of its place, so that a few types do for all routes.
@(private)
FIELDS := [?]string{"a", "b", "c", "d", "e", "f"}
@(private)
Texts :: struct {
	a: string `default:""`,
	b: string `default:""`,
	c: string `default:""`,
	d: string `default:""`,
	e: string `default:""`,
	f: string `default:""`,
	q: string `default:""`, // comes in the query
}
@(private)
One_Number :: struct {
	a: i64,
}
@(private)
Two_Numbers :: struct {
	a, b: i64,
}
@(private)
Number_And_Text :: struct {
	a: i64,
	b: string,
}
@(private)
Text_And_Number :: struct {
	a: string,
	b: i64,
}
@(private)
Small :: struct {
	a: i32,
}
@(private)
Flag :: struct {
	a: bool,
}

// Opening is what the contract of an app needs to know, which gets nothing but the app.
@(private)
Opening :: struct {
	lines:  []Line,
	also:   Also,
	number: int,
}

@(private)
opened :: proc(lines: []Line, also: Also, number: int) -> (app: ^runik.App, problem: string) {
	opening := Opening{lines, also, number}
	context.user_ptr = &opening
	app = new(runik.App)
	problem = runik.open(app, proc(app: ^runik.App) {
		opening := (^Opening)(context.user_ptr)
		for line in opening.lines {
			switch line.types {
			case "":         add(app, line, Texts)
			case "i64":      add(app, line, One_Number)
			case "i64 i64":  add(app, line, Two_Numbers)
			case "i64 text": add(app, line, Number_And_Text)
			case "text i64": add(app, line, Text_And_Number)
			case "i32":      add(app, line, Small)
			case "bool":     add(app, line, Flag)
			case:            fmt.panicf("no input here has parameters of these types: %s", line.types)
			}
		}
		if opening.also != nil {
			opening.also(app, opening.number)
		}
	})
	return
}

// add gives the parameters of a route the names of the fields. Two with the same name keep one name.
@(private)
add :: proc(app: ^runik.App, line: Line, $T: typeid) {
	method, _, _ := strings.partition(line.pattern, " ")
	parts := parts_of(line.pattern)
	names: [dynamic]string
	for &part in parts {
		if name, is_param := param(part); is_param {
			at := -1
			for earlier, i in names {
				if earlier == name {
					at = i
				}
			}
			if at < 0 {
				at = len(names)
				append(&names, name)
			}
			part = strings.concatenate({":", FIELDS[at]})
		}
	}
	handler :: proc(caps: ^None, input: T) -> T {
		return input
	}
	runik.route(app, strings.concatenate({method, " ", strings.join(parts, "/")}), proc(caps: ^None, input: T) -> T, handler)
}

@(private)
shut :: proc(app: ^^runik.App) {
	if app^ != nil {
		runik.close(app^)
		app^ = nil
	}
}
