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
@(private)
Page :: struct {
	pieces: []Piece,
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
	name:  string,
	line:  int,
	piece: int, // the section
	spot:  Spot, // where it began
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
		walk(&spot, html)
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
			if spot.inside != last.spot.inside || spot.quote != last.spot.quote || settled(spot.part) != settled(last.spot.part) {
				return nil, line, fmt.aprintf("the HTML of %s, from line %d to here, has to end where it began: whole tags, or a part of one attribute", name, last.line)
			}
			// Nobody knows whether what is in the section will be there.
			spot.before = last.spot.before
			spot.is_split ||= spot.part == .Name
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
			if spot.inside == .Tag && spot.part == .Element {
				return nil, line, "a section cannot be in the name of a tag"
			}
			spot.is_split ||= spot.part == .Name
			append(&open, Open{name, line, len(pieces), spot})
			if mark == '#' {
				row := plain_type(piece.type)
				if list, is_list := runtime.type_info_base(row).variant.(^runtime.Type_Info_Slice); is_list {
					row = list.elem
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
	return new_clone(Page{pieces[:]}), 0, ""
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

// Part is where a place is inside of a tag.
@(private = "file")
Part :: enum u8 {
	Element,
	Between,
	Name,
	Named, // a space came after the name
	Equals,
	Bare, // a value without quotes
}

// Spot is a place in the HTML of a page, as a browser sees it.
@(private = "file")
Spot :: struct {
	inside:   enum u8 {
		Text,
		Remark,
		Code, // of a script or a style
		Tag,
		Value, // of an attribute, between quotes
	},
	part:     Part,
	quote:    byte,
	element:  [dynamic; 24]byte, // in small letters, as much as fits
	name:     [dynamic; 24]byte, // of the attribute
	is_split: bool, // a section begins or ends inside of this name
	before:   [dynamic; 24]byte, // what the value of the attribute begins with
}

// settled is Between where a section may begin or end in a tag: before an attribute or after it.
@(private = "file")
settled :: proc(part: Part) -> Part {
	return .Between if part == .Name || part == .Named else part
}

@(private = "file")
walk :: proc(s: ^Spot, html: string) {
	is_space :: proc(c: byte) -> bool {
		return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
	}
	small :: proc(c: byte) -> byte {
		return c | 0x20 if c >= 'A' && c <= 'Z' else c
	}
	for i := 0; i < len(html); i += 1 {
		c := html[i]
		behind := html[i + 1:]
		switch s.inside {
		case .Text, .Code:
			if c != '<' {
				continue
			}
			if s.inside == .Code {
				if len(behind) <= len(s.element) || !strings.equal_fold(behind[1:][:len(s.element)], string(s.element[:])) || behind[0] != '/' {
					continue
				}
			} else if strings.has_prefix(behind, "!--") {
				s.inside = .Remark
				i += 3
				continue
			} else if behind != "" {
				switch behind[0] {
				case 'a' ..= 'z', 'A' ..= 'Z', '/', '!', '?':
				case:
					continue // as in 1 < 2
				}
			}
			s.inside, s.part = .Tag, .Element
			clear(&s.element)
		case .Remark:
			if c == '-' && strings.has_prefix(behind, "->") {
				s.inside = .Text
				i += 2
			}
		case .Value:
			if c == s.quote {
				s.inside, s.part, s.quote = .Tag, .Between, 0
			} else {
				append(&s.before, small(c))
			}
		case .Tag:
			switch {
			case c == '>':
				element := string(s.element[:])
				s.inside = .Code if element == "script" || element == "style" else .Text
			case s.part == .Element:
				if is_space(c) || c == '/' && len(s.element) > 0 {
					s.part = .Between
				} else {
					append(&s.element, small(c))
				}
			case is_space(c):
				if s.part == .Name {
					s.part = .Named
				} else if s.part == .Bare {
					s.part = .Between
				}
			case s.part == .Bare:
			case s.part == .Equals:
				s.part = .Bare
				if c == '"' || c == '\'' {
					s.inside, s.quote = .Value, c
					clear(&s.before)
				}
			case c == '=' && s.part != .Between:
				s.part = .Equals
			case c == '/':
				s.part = .Between
			case:
				if s.part != .Name {
					s.part, s.is_split = .Name, false
					clear(&s.name)
				}
				append(&s.name, small(c))
			}
		}
	}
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
	switch s.inside {
	case .Text:
		return .Value, ""
	case .Remark:
		return .Html, "a remark of HTML goes to every client: write {{! ... }}, or no value in it"
	case .Code:
		return .Html, "a value in a script or a style could become code: put it into an attribute, as in " + FOR_A_SCRIPT
	case .Tag:
		return .Html, `a value in a tag needs quotes around it, as in class="{{state}}"`
	case .Value:
	}
	if s.is_split {
		return .Html, "the name of this attribute is not the same every time, because a section begins or ends in it: write each name whole"
	}
	if strings.has_prefix(name, "on") || name == "style" || name == "srcdoc" {
		return .Html, fmt.aprintf("%s holds code, and a value there could become a part of it: put it into another attribute, as in %s", name, FOR_A_SCRIPT)
	}
	if !slice.contains(ADDRESSES[:], name) {
		return .Value, ""
	}
	if _, is_text := runtime.type_info_base(plain_type(type)).variant.(^runtime.Type_Info_String); is_text {
		before := string(s.before[:])
		scheme, colon, _ := strings.partition(before, ":")
		if strings.contains_any(scheme, "/?#") {
			colon = "" // it is a part of the address
		}
		switch {
		case colon != "" && scheme != "http" && scheme != "https" && scheme != "mailto" && scheme != "tel",
		     colon == "" && !strings.contains_any(before, "/?#"):
			return .Html, fmt.aprintf(`a text may not be the beginning of %s, because it could be "javascript:...": write what comes before it, as in %s`, name, `href="/notes/{{id}}"`)
		}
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

@(private = "file", rodata)
ENTITIES := [256]string {
	'<'  = "&lt;",
	'>'  = "&gt;",
	'&'  = "&amp;",
	'"'  = "&quot;",
	'\'' = "&#39;",
}

// write_escaped writes a text so that a browser shows it as it is. Most of a text needs no entity, so it
// looks at sixteen bytes at a time, and at each byte only where one of them does.
@(private)
write_escaped :: proc(b: ^strings.Builder, text: string) -> bool {
	STEP :: 16
	written := 0
	seen: byte // all bytes on top of each other
	for i := 0; i < len(text); {
		if i + STEP <= len(text) {
			some := intrinsics.unaligned_load((^simd.u8x16)(raw_data(text[i:])))
			found := simd.lanes_eq(some, simd.u8x16('<')) | simd.lanes_eq(some, simd.u8x16('>')) | simd.lanes_eq(some, simd.u8x16('&')) | simd.lanes_eq(some, simd.u8x16('"')) | simd.lanes_eq(some, simd.u8x16('\'')) | simd.lanes_eq(some, simd.u8x16(0))
			seen |= simd.reduce_or(some)
			if simd.reduce_or(found) == 0 {
				i += STEP
				continue
			}
		}
		for end := min(i + STEP, len(text)); i < end; i += 1 {
			c := text[i]
			seen |= c
			if c == 0 {
				return false
			}
			if ENTITIES[c] != "" {
				put(b, text[written:i])
				put(b, ENTITIES[c])
				written = i + 1
			}
		}
	}
	put(b, text[written:])
	return seen < 0x80 || utf8.valid_string(text)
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
