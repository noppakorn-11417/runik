#+build !freestanding
package runik

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:simd"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// A page is HTML with the answer of an operation in it, in the language of Mustache:
//
//	{{title}}                     the value of a field
//	{{#notes}} ... {{/notes}}     once for each row of a list, or when there is something
//	{{^notes}} ... {{/notes}}     when there is nothing
//	{{! a remark }}
//
// It is read once, when the app opens, together with the type of the answer. So a name that the answer does
// not have is found before anybody asks for the page.
//
// No value can become HTML or a script. Each one is escaped, which is enough between two tags and between the
// quotes of an attribute. In an address, such as href, it is written the way addresses are. Everywhere else a
// value is refused, and the app does not open.
//
// A page is read as a browser reads it, with one exception. In <noscript>, <select>, <svg> and <math> a browser can
// see an end where this does not, or the other way around, when somebody puts the end of an element into the quotes of
// an attribute, as in <noscript><a title="</noscript>...">. Nobody writes that by mistake.
@(private)
Page :: struct {
	pieces: []Piece,
	size:   int, // about what the last ones took, so that the next one begins with that much room
}

@(private = "file")
Piece :: struct {
	kind:  Kind,
	html:  string,
	type:  ^runtime.Type_Info, // of the value, or of what a section is about
	level: int, // where that is: in the answer for 0, in the row of the first section around it for 1
	at:    uintptr, // in there
	inner: int, // how many of the next pieces belong to the section
}

@(private = "file")
Kind :: enum u8 {
	Html,
	Value,
	Address, // a value in an address
	Section,
	Unless,
}

// How many sections can be inside of each other.
@(private = "file")
DEEPEST :: 8

@(private = "file")
LARGEST_PAGE :: 16 * mem.Megabyte

// pages tells the app which pages its operations may answer with: every .html file of its folder pages. The
// generated contract calls it before it names the operations.
pages :: proc(app: ^App, files: []runtime.Load_Directory_File, loc := #caller_location) {
	app.pages = files
	when DEV {
		app.pages = read_folder(loc, "pages")
	}
}

@(private = "file")
FOLDER :: "pages/"

// page_named reads the page of an operation. `path` is as in the contract: "pages/note.html".
@(private)
page_named :: proc(app: ^App, path: string, answer: ^runtime.Type_Info) -> (page: ^Page, problem: string) {
	for file in app.pages {
		if strings.trim_prefix(path, FOLDER) == file.name {
			line: int
			if page, line, problem = read_page(string(file.data), answer); problem != "" {
				problem = fmt.aprintf("%s:%d: %s", path, line, problem)
			}
			return
		}
	}
	return nil, fmt.aprintf("there is no file %s", path)
}

// unused_page finds a page that no operation answers with.
@(private)
unused_page :: proc(app: ^App) -> (problem: string) {
	next: for file in app.pages {
		if !strings.has_suffix(file.name, ".html") {
			continue
		}
		for r in app.routes {
			if strings.trim_prefix(r.file, FOLDER) == file.name {
				continue next
			}
		}
		return fmt.aprintf("%s%s:1: no operation answers with this page", FOLDER, file.name)
	}
	return ""
}

@(private = "file")
Open :: struct {
	name:    string,
	line:    int,
	piece:   int, // the section
	spot:    Spot, // where it began
	is_list: bool,
}

@(private)
read_page :: proc(text: string, answer: ^runtime.Type_Info) -> (page: ^Page, line: int, problem: string) {
	pieces := make([dynamic]Piece)
	defer if problem != "" {
		delete(pieces)
	}
	open: [dynamic; DEEPEST]Open
	levels: [dynamic; DEEPEST + 1]^runtime.Type_Info
	append(&levels, answer)
	spot: Spot
	rest := text
	line = 1
	skipped := 0 // lines of a tag itself
	for rest != "" {
		line += skipped
		start := strings.index(rest, "{{")
		html := rest if start < 0 else rest[:start]
		rest = rest[len(html):]
		tag: string
		if start >= 0 {
			end := strings.index(rest, "}}")
			if end < 0 {
				return nil, line + strings.count(html, "\n"), "a {{ has no }}"
			}
			tag = rest[2:end]
			rest = rest[end + 2:]
		}
		mark := tag[0] if tag != "" else 0
		line += strings.count(html, "\n")
		skipped = strings.count(tag, "\n")
		if mark == '#' || mark == '^' || mark == '/' || mark == '!' {
			// A tag that shows nothing takes its line with it when it is alone there.
			before := html[strings.last_index_byte(html, '\n') + 1:]
			after := rest[:strings.index_byte(rest, '\n') + 1]
			begins := len(before) < len(html) || line == 1 && len(pieces) == 0
			if begins && after != "" && strings.trim_space(before) == "" && strings.trim_space(after) == "" {
				html = html[:len(html) - len(before)]
				rest = rest[len(after):]
				skipped += 1
			}
		}
		at: int
		if at, problem = walk(&spot, html); problem != "" {
			return nil, line - strings.count(html[at:], "\n"), problem
		}
		if html != "" {
			append(&pieces, Piece{html = html})
		}
		if start < 0 {
			break
		}

		name := strings.trim_space(tag[1:] if strings.contains_rune("#^/!&{>=", rune(mark)) else tag)
		switch mark {
		case '!':
		case '&', '{':
			return nil, line, fmt.aprintf("every value is escaped: write %s", in_braces("", strings.trim_right(name, "}")))
		case '>', '=':
			return nil, line, fmt.aprintf("%s is a part of Mustache that is not here yet", in_braces("", tag))
		case '/':
			if len(open) == 0 {
				return nil, line, fmt.aprintf("%s closes nothing", in_braces("/", name))
			}
			last := pop(&open)
			if last.name != name {
				return nil, line, fmt.aprintf("%s comes before the end of %s, from line %d", in_braces("/", name), in_braces("#", last.name), last.line)
			}
			fits: bool
			if spot, fits = joined(last.spot, spot, last.is_list); !fits {
				return nil, line, fmt.aprintf("the HTML of %s, from line %d to here, has to end where it began: whole tags, or a part of one attribute", name, last.line)
			}
			pieces[last.piece].inner = len(pieces) - last.piece - 1
			if pieces[last.piece].kind == .Section {
				pop(&levels)
			}
		case '#', '^':
			piece: Piece
			if piece, problem = find_value(levels[:], name); problem != "" {
				return nil, line, problem
			}
			piece.kind = .Section if mark == '#' else .Unless
			if len(open) == DEEPEST {
				return nil, line, fmt.aprintf("more than %d sections are inside of each other", DEEPEST)
			}
			#partial switch spot.inside {
			case .Element:
				return nil, line, fmt.aprintf("a section cannot begin in the name of a tag: write a space before %s", in_braces(tag[:1], name))
			case .Opens, .Closes, .Marks:
				return nil, line, "a section cannot be in the name of a tag"
			}
			append(&open, Open{name, line, len(pieces), spot, false})
			if mark == '#' {
				row := plain_type(piece.type)
				if list, is_list := runtime.type_info_base(row).variant.(^runtime.Type_Info_Slice); is_list {
					row = list.elem
					open[len(open) - 1].is_list = true
				}
				append(&levels, row)
			}
			append(&pieces, piece)
		case:
			piece: Piece
			if piece, problem = find_value(levels[:], name); problem != "" {
				return nil, line, problem
			}
			#partial switch _ in runtime.type_info_base(plain_type(piece.type)).variant {
			case ^runtime.Type_Info_Slice:
				return nil, line, fmt.aprintf("%s is a list: write %s ... %s for each of its rows", name, in_braces("#", name), in_braces("/", name))
			case ^runtime.Type_Info_Struct:
				return nil, line, fmt.aprintf("%s has more than one value: name one of its fields, as in %s", name, in_braces("", fmt.tprintf("%s.id", name)))
			}
			if piece.kind, problem = value_at(&spot, piece.type); problem != "" {
				return nil, line, problem
			}
			append(&pieces, piece)
			append(&spot.before, 'x') // something is there now
		}
	}
	if len(open) > 0 {
		return nil, open[0].line, fmt.aprintf("%s has no %s", in_braces("#", open[0].name), in_braces("/", open[0].name))
	}
	if spot.inside != .Text {
		return nil, line, "the page ends inside of a tag"
	}
	return new_clone(Page{pieces = pieces[:]}), 0, ""
}

@(private = "file")
in_braces :: proc(mark, name: string) -> string {
	return strings.concatenate({"{{", mark, name, "}}"}, context.temp_allocator)
}

// find_value looks for a name in the innermost row first, then in what is around it. `.` is the row itself.
@(private = "file")
find_value :: proc(levels: []^runtime.Type_Info, name: string) -> (piece: Piece, problem: string) {
	if name == "." {
		return {level = len(levels) - 1, type = levels[len(levels) - 1]}, ""
	}
	first, _, rest := strings.partition(name, ".")
	#reverse for level, i in levels {
		fields, is_struct := runtime.type_info_base(plain_type(level)).variant.(^runtime.Type_Info_Struct)
		j := field_named(fields, first) if is_struct else -1
		if j < 0 {
			continue
		}
		piece = {level = i, type = fields.types[j], at = fields.offsets[j]}
		for part in strings.split_iterator(&rest, ".") {
			if is_maybe(piece.type) {
				return {}, fmt.aprintf("%s may be missing: write %s ... %s around its fields", first, in_braces("#", first), in_braces("/", first))
			}
			fields, is_struct = runtime.type_info_base(piece.type).variant.(^runtime.Type_Info_Struct)
			j = field_named(fields, part) if is_struct else -1
			if j < 0 {
				return {}, fmt.aprintf("%s has no field %s", type_text(piece.type), part)
			}
			piece.at += fields.offsets[j]
			piece.type = fields.types[j]
		}
		if plain_type(piece.type).id == Json {
			return {}, fmt.aprintf("%s may be any JSON, and a page has no place for that: give the page values of their own", name)
		}
		return piece, ""
	}
	return {}, fmt.aprintf("%s has no field %s", type_text(levels[len(levels) - 1]), name)
}

// Spot is a place in the HTML of a page as a browser sees it. It is found byte by byte, in the way of the HTML
// standard (13.2.5, Tokenization), so nothing changes when a tag of Mustache stands in the middle of something.
//
// Behind a section it is one place for two: with what is in the section, and without it. See joined.
@(private = "file")
Spot :: struct {
	inside:   Inside,
	seen:     u8, // how much of what ends a remark, a script or a text there has been
	hides:    u8, // how much of <!-- there has been in a script
	quote:    byte, // around the value of an attribute
	element:  [dynamic; 24]byte, // in small letters, as much as fits, with a / in front for one that ends
	name:     [dynamic; 24]byte, // of the attribute
	is_split: bool, // the name is another one with a section than without it
	is_apart: bool, // a = would come behind a name with a section and not without it, or the other way around
	is_glued: bool, // a letter would go on with a name without the section, and begin one with it
	address:  bit_set[Address], // of the value of the attribute, with and without its sections
	before:   [dynamic; 24]byte, // what that value begins with, as long as it could be a scheme
}

@(private = "file")
Inside :: enum u8 {
	Text,
	Opens, // behind a <
	Closes, // behind a </
	Marks, // behind a <!
	Remark, // <!-- ... -->
	Other, // <!DOCTYPE html>, or anything else up to the next >
	Element, // the name of a tag
	Between, // in a tag, before an attribute or behind one
	Name, // of an attribute
	Named, // a space came behind the name
	Equals,
	Bare, // a value without quotes
	Value, // a value between quotes
	Code, // of a script or a style, or something that no browser shows
	Plain, // in an element that holds nothing but text
}

// Address says how far an address has come. A text may only be where it does not decide what the address does.
@(private = "file")
Address :: enum u8 {
	Begins, // it could still become "javascript:..."
	Leads, // to a page: there was a /, a ? or a #, or one of SCHEMES
	Runs, // it begins with something else and a colon
}

@(private = "file", rodata)
SCHEMES := [?]string{"http", "https", "mailto", "tel"}

// What there has been of a remark: Spot.seen. A browser also takes <!--> and <!---> for a whole one, and --!> for an end.
@(private = "file")
DASH, DASHES, BANG, BEGUN, BEGUN_DASH :: 1, 2, 3, 4, 5
@(private = "file", rodata)
AFTER_DASH := [?]u8{0 = DASH, DASH = DASHES, DASHES = DASHES, BANG = DASH, BEGUN = BEGUN_DASH, BEGUN_DASH = DASHES}

@(private = "file", rodata)
HIDES := [?]byte{'<', '!', '-', '-'}

@(private = "file")
NOT_THE_SAME :: "the name of this attribute is not the same every time, because a section begins or ends in it: write each name whole"

// walk goes over the HTML between two tags of Mustache. The problem is with the byte at `at`.
@(private = "file")
walk :: proc(s: ^Spot, html: string) -> (at: int, problem: string) {
	is_space :: proc(c: byte) -> bool {
		return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
	}
	small :: proc(c: byte) -> byte {
		return c | 0x20 if c >= 'A' && c <= 'Z' else c
	}
	is_letter :: proc(c: byte) -> bool {
		return c | 0x20 >= 'a' && c | 0x20 <= 'z'
	}
	element :: proc(s: ^Spot, c: byte) {
		s.inside = .Element
		append(&s.element, small(c))
	}
	name :: proc(s: ^Spot, c: byte) {
		s.inside = .Name
		s.is_split, s.is_apart, s.is_glued = s.is_glued, false, false
		clear(&s.name)
		append(&s.name, small(c))
	}
	between :: proc(s: ^Spot) {
		s.inside = .Between
		s.is_split, s.is_apart, s.is_glued = false, false, false
	}
	// end is the > of a tag. What comes behind it depends on the element.
	end :: proc(s: ^Spot) {
		kept := s.element
		s^ = {}
		switch string(kept[:]) {
		case "script", "style", "iframe", "xmp", "noembed", "noframes":
			s.inside, s.element = .Code, kept
		case "textarea", "title":
			s.inside, s.element = .Plain, kept
		}
	}
	for i in 0 ..< len(html) {
		c := html[i]
		switch s.inside {
		case .Text:
			if c == '<' {
				s.inside = .Opens
			}
		case .Opens:
			clear(&s.element)
			switch {
			case is_letter(c):
				element(s, c)
			case c == '/':
				s.inside = .Closes
			case c == '!':
				s.inside, s.seen = .Marks, 0
			case c == '?':
				s.inside = .Other
			case c != '<':
				s.inside = .Text // as in 1 < 2
			}
		case .Closes:
			switch {
			case is_letter(c):
				append(&s.element, '/')
				element(s, c)
			case c == '>':
				s.inside = .Text
			case:
				s.inside = .Other
			}
		case .Marks:
			switch {
			case c == '-' && s.seen == 0:
				s.seen = DASH
			case c == '-':
				s.inside, s.seen = .Remark, BEGUN
			case c == '>':
				s.inside = .Text
			case:
				s.inside = .Other
			}
		case .Other:
			if c == '>' {
				s.inside = .Text
			}
		case .Remark:
			switch {
			case c == '>' && s.seen >= DASHES:
				s.inside, s.seen = .Text, 0
			case c == '-':
				s.seen = AFTER_DASH[s.seen]
			case c == '!' && s.seen == DASHES:
				s.seen = BANG
			case:
				s.seen = 0
			}
		case .Element:
			switch {
			case c == '>':
				end(s)
			case is_space(c), c == '/':
				between(s)
			case:
				element(s, c)
			}
		case .Between, .Name, .Named:
			switch {
			case c == '>':
				end(s)
			case c == '/':
				between(s)
			case is_space(c):
				s.is_glued = false
				if s.inside == .Name {
					s.inside = .Named
				}
			case c == '=' && s.is_apart:
				return i, NOT_THE_SAME
			case c == '=' && s.inside != .Between:
				s.inside = .Equals
			case s.inside == .Name:
				s.is_apart, s.is_glued = false, false
				append(&s.name, small(c))
			case:
				name(s, c)
			}
		case .Equals:
			switch {
			case c == '>':
				end(s)
			case c == '"', c == '\'':
				s.inside, s.quote, s.address = .Value, c, {.Begins}
				clear(&s.before)
			case !is_space(c):
				s.inside = .Bare
			}
		case .Bare:
			switch {
			case c == '>':
				end(s)
			case is_space(c):
				between(s)
			}
		case .Value:
			switch {
			case c == s.quote:
				s.quote = 0
				between(s)
			case .Begins not_in s.address:
			case c == '/', c == '?', c == '#':
				s.address += {.Leads}
				s.address -= {.Begins}
			case c == ':':
				s.address += {.Leads if slice.contains(SCHEMES[:], string(s.before[:])) else .Runs}
				s.address -= {.Begins}
			case:
				append(&s.before, small(c))
			}
		case .Code, .Plain:
			// It ends with </ and the name of its element, and a space, a / or a > behind that.
			was := int(s.seen)
			s.seen = 1 if c == '<' else 0
			switch {
			case was == 1 && c == '/', was > 1 && was < len(s.element) + 2 && small(c) == s.element[was - 2]:
				s.seen = u8(was + 1)
			case was == len(s.element) + 2 && (is_space(c) || c == '/' || c == '>'):
				s^ = {inside = .Between}
				append(&s.element, '/')
				if c == '>' {
					end(s)
				}
				continue
			case s.inside == .Plain && (was > 1 || was == 1 && (is_letter(c) || c == '!' || c == '?')):
				return i, fmt.aprintf("only text can be inside of <%s>: write &lt; for a <", string(s.element[:]))
			}
			if string(s.element[:]) == "script" {
				// Behind <!-- and <script a script does not end with the next </script>.
				s.hides = s.hides + 1 if c == HIDES[s.hides] else 1 if c == '<' else 0
				if int(s.hides) == len(HIDES) {
					return i, "a script with <!-- in it can end somewhere else than it seems: leave the <!-- out"
				}
			}
		}
	}
	return
}

// joined makes one place of two: behind a section that is not there, and behind one that is. They fit when whatever
// comes next is the same thing in both. What only looks the same until a certain byte comes is in is_split, is_apart
// and is_glued. A list can be there more than once, so it has to end exactly where it began.
@(private = "file")
joined :: proc(without, with: Spot, is_list: bool) -> (spot: Spot, fits: bool) {
	IN_TAG :: bit_set[Inside]{.Between, .Name, .Named}
	without := without
	spot = with
	is_same_name := string(without.name[:]) == string(spot.name[:])
	switch {
	case without.inside == .Text && spot.inside == .Text:
		return {}, true
	case string(without.element[:]) != string(spot.element[:]):
		return
	case without.inside in IN_TAG && spot.inside in IN_TAG:
		is_same := without.inside == spot.inside && (spot.inside == .Between || is_same_name)
		spot.is_split ||= without.is_split || !is_same
		spot.is_apart ||= without.is_apart || (without.inside == .Between) != (spot.inside == .Between)
		spot.is_glued ||= without.is_glued || without.inside == .Name && spot.inside != .Name
		return spot, is_same || !is_list
	case without.inside != spot.inside, without.quote != spot.quote, without.seen != spot.seen, without.hides != spot.hides, !is_same_name:
		return
	}
	if .Begins in without.address {
		if .Begins in spot.address && string(without.before[:]) != string(spot.before[:]) {
			clear(&without.before)
			append(&without.before, '?') // no scheme has that
		}
		spot.before = without.before
	}
	spot.address += without.address
	spot.is_split ||= without.is_split
	return spot, true
}

// The attributes that a browser follows. A text there could be "javascript:...".
@(private = "file", rodata)
ADDRESSES := [?]string{"href", "src", "action", "formaction", "data", "poster", "cite", "srcset", "ping", "background", "xlink:href"}

@(private = "file")
FOR_A_SCRIPT :: `data-id="{{id}}"`

// value_at says how a value is written at a place, or why none may stand there.
@(private = "file")
value_at :: proc(s: ^Spot, type: ^runtime.Type_Info) -> (kind: Kind, problem: string) {
	name := string(s.name[:])
	#partial switch s.inside {
	case .Text:
		return .Value, ""
	case .Remark, .Other:
		return .Html, "a remark of HTML goes to every client: write {{! ... }}, or no value in it"
	case .Code:
		if element := string(s.element[:]); element != "script" && element != "style" {
			return .Html, fmt.aprintf("no browser shows what is inside of <%s>: put the value somewhere else", element)
		}
		return .Html, "a value in a script or a style could become code: put it into an attribute, as in " + FOR_A_SCRIPT
	case .Value:
	case:
		if s.inside == .Plain && s.seen == 0 {
			return .Value, ""
		}
		return .Html, `a value in a tag needs quotes around it, as in class="{{state}}"`
	}
	if s.is_split {
		return .Html, NOT_THE_SAME
	}
	if strings.has_prefix(name, "on") || name == "style" || name == "srcdoc" {
		return .Html, fmt.aprintf("%s holds code, and a value there could become a part of it: put it into another attribute, as in %s", name, FOR_A_SCRIPT)
	}
	if !slice.contains(ADDRESSES[:], name) {
		return .Value, ""
	}
	if _, is_text := runtime.type_info_base(plain_type(type)).variant.(^runtime.Type_Info_String); is_text && s.address != {.Leads} {
		return .Html, fmt.aprintf(`a text may not be the beginning of %s, because it could be "javascript:...": write what comes before it, as in %s`, name, `href="/notes/{{id}}"`)
	}
	return .Address, ""
}

// write_page puts an answer into its page. It fails on what to_json fails on, and on a page that gets larger
// than an answer may be.
@(private)
write_page :: proc(b: ^strings.Builder, page: ^Page, answer: rawptr) -> (problem: string) {
	levels: [DEEPEST + 1]rawptr
	levels[0] = answer
	if !write_pieces(b, page.pieces, &levels, 0) {
		return "its page is larger than 16 MB" if len(b.buf) > LARGEST_PAGE else "its page holds " + UNWRITABLE
	}
	return ""
}

@(private = "file")
write_pieces :: proc(b: ^strings.Builder, pieces: []Piece, levels: ^[DEEPEST + 1]rawptr, depth: int) -> bool {
	for i := 0; i < len(pieces); i += 1 {
		piece := &pieces[i]
		if piece.kind == .Html {
			put(b, piece.html)
			continue
		}
		at := rawptr(uintptr(levels[piece.level]) + piece.at)
		if piece.kind < .Section {
			write_value(b, at, piece.type, piece.kind) or_return
			continue
		}
		inner := pieces[i + 1:][:piece.inner]
		i += piece.inner
		if is_nothing(at, piece.type) != (piece.kind == .Unless) {
			continue
		}
		list, is_list := runtime.type_info_base(plain_type(piece.type)).variant.(^runtime.Type_Info_Slice)
		switch {
		case piece.kind == .Unless:
			write_pieces(b, inner, levels, depth) or_return
		case is_list:
			rows := (^runtime.Raw_Slice)(at)
			for row in 0 ..< rows.len {
				levels[depth + 1] = rawptr(uintptr(rows.data) + uintptr(row * list.elem_size))
				write_pieces(b, inner, levels, depth + 1) or_return
			}
		case:
			levels[depth + 1] = at
			write_pieces(b, inner, levels, depth + 1) or_return
		}
	}
	return len(b.buf) <= LARGEST_PAGE
}

// is_nothing is true for what is missing, an empty list, an empty text, and false. A number is something.
@(private = "file")
is_nothing :: proc(at: rawptr, type: ^runtime.Type_Info) -> bool {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		return !has_value(at, type) || is_nothing(at, t.variants[0])
	case ^runtime.Type_Info_Slice:
		return (^runtime.Raw_Slice)(at).len == 0
	case ^runtime.Type_Info_String:
		return (^string)(at)^ == ""
	case ^runtime.Type_Info_Boolean:
		return !(^bool)(at)^
	}
	return false
}

@(private = "file")
write_value :: proc(b: ^strings.Builder, at: rawptr, type: ^runtime.Type_Info, kind: Kind) -> bool {
	if type.id == Time {
		text := time_text((^Time)(at)^) or_return
		put(b, text)
		return true
	}
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		return !has_value(at, type) || write_value(b, at, t.variants[0], kind)
	case ^runtime.Type_Info_String:
		return write_in_address(b, (^string)(at)^) if kind == .Address else write_escaped(b, (^string)(at)^)
	case ^runtime.Type_Info_Enum:
		name := reflect.enum_name_from_value_any({at, type.id}) or_return
		return write_in_address(b, name) if kind == .Address else write_escaped(b, name)
	}
	return write_json(b, at, type) // a number, true or false
}

// Entity stands for a character that means something in HTML. It is eight bytes, so that it is written at once.
@(private = "file")
Entity :: struct {
	text: [7]byte,
	size: u8,
}

@(private = "file", rodata)
ENTITIES := [256]Entity {
	'<'  = {{'&', 'l', 't', ';', 0, 0, 0}, 4},
	'>'  = {{'&', 'g', 't', ';', 0, 0, 0}, 4},
	'&'  = {{'&', 'a', 'm', 'p', ';', 0, 0}, 5},
	'"'  = {{'&', 'q', 'u', 'o', 't', ';', 0}, 6},
	'\'' = {{'&', '#', '3', '9', ';', 0, 0}, 5},
}

// write_escaped writes a text so that a browser shows it as it is. It copies sixteen bytes at a time, and behind an
// entity it copies what is left of them once more. It fails where the text has a zero or is not UTF-8.
@(private)
write_escaped :: proc(b: ^strings.Builder, text: string) -> bool {
	STEP :: 16
	last: [3 * STEP]byte // the end of the text, because up to 32 bytes are read from where a step begins
	from := raw_data(text)
	first, behind := len(text), 0 // around everything that is not ASCII
	for at := 0; at < len(text); at += STEP {
		size := min(len(text) - at, STEP)
		if len(text) - at < 2 * STEP && from != raw_data(last[STEP:]) {
			copy(last[:], text[at:])
			from = raw_data(last[:])
		}
		some := intrinsics.unaligned_load((^simd.u8x16)(from))
		to := room(b, 7 * STEP) // for sixteen entities, and for what is copied behind the last one
		intrinsics.unaligned_store((^simd.u8x16)(to), some)
		done, written := 0, 0
		is_special := simd.lanes_eq(some, simd.u8x16('<')) | simd.lanes_eq(some, simd.u8x16('>')) | simd.lanes_eq(some, simd.u8x16('&')) | simd.lanes_eq(some, simd.u8x16('"')) | simd.lanes_eq(some, simd.u8x16('\'')) | simd.lanes_eq(some, simd.u8x16(0))
		for places := places_of(is_special); places != 0; places &= places - 1 {
			place := int(intrinsics.count_trailing_zeros(places))
			if place >= size {
				break // behind the text
			}
			entity := ENTITIES[from[place]]
			if entity.size == 0 {
				return false
			}
			written += place - done
			intrinsics.unaligned_store((^Entity)(to[written:]), entity)
			written += int(entity.size)
			done = place + 1
			intrinsics.unaligned_store((^simd.u8x16)(to[written:]), intrinsics.unaligned_load((^simd.u8x16)(from[done:])))
		}
		took(b, written + size - done)
		if places := places_of(some); places != 0 {
			first = min(first, at + int(intrinsics.count_trailing_zeros(places)))
			behind = at + STEP - int(intrinsics.count_leading_zeros(places))
		}
		from = from[STEP:]
	}
	return first >= behind || utf8.valid_string(text[first:behind])
}

// places_of has a bit for each byte that is 0x80 or more.
@(private = "file")
places_of :: #force_inline proc(some: simd.u8x16) -> u16 {
	return transmute(u16)simd.extract_msbs(some) if simd.reduce_max(some) >= 0x80 else 0
}

// write_in_address writes a text as a part of an address, so that `/tags/{{name}}` is right for every name.
@(private = "file")
write_in_address :: proc(b: ^strings.Builder, text: string) -> bool {
	hex := "0123456789ABCDEF"
	for c in transmute([]byte)text {
		switch c {
		case 0:
			return false
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '~':
			strings.write_byte(b, c)
		case:
			strings.write_byte(b, '%')
			strings.write_byte(b, hex[c >> 4])
			strings.write_byte(b, hex[c & 15])
		}
	}
	return utf8.valid_string(text)
}
