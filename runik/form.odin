#+build !freestanding
package runik

import "base:intrinsics"
import "core:bytes"
import "core:simd"
import "core:strings"
import "core:unicode/utf8"

// What a <form> of HTML sends, in its two ways:
//
//	title=eggs+%26+milk&done=on             application/x-www-form-urlencoded
//
//	--boundary\r\n                          multipart/form-data; boundary=boundary
//	Content-Disposition: form-data; name="photo"; filename="a.png"\r\n
//	Content-Type: image/png\r\n
//	\r\n
//	the bytes of the file\r\n
//	--boundary--\r\n
//
// A filter in front of an app reads the same bytes with a reader of its own. When the two see different parts, whoever
// knows how gets something past it. So nothing is guessed or forgiven here: what is not written the way a browser
// writes it is refused. In a body that is taken, `--boundary` stands nowhere but between two parts. So a reader that
// looks for it in another way, in the middle of a line or behind a bare \n, finds the same parts.
@(private)
MOST_PARTS :: 1000
@(private)
MOST_HEADERS :: 8 * 1024 // of one part, in bytes, with the empty line behind them
@(private)
MOST_BOUNDARY :: 70 // as RFC 2046 says

// One field of a form, as it was sent.
@(private)
Form_Part :: struct {
	name:         string, // with %22, %0D and %0A of a browser turned back
	filename:     Maybe(string), // nil when the part is no file. The same three are turned back
	content_type: string, // empty when it says none
	contents:     []byte, // lies in the body, it is not copied. Only a urlencoded one with an escape is
}

@(private = "file")
BREAKS_OFF :: "the form breaks off before its last boundary"
@(private = "file")
NOT_ALONE :: `a boundary needs a line of its own, with \r\n before it and behind it`
@(private = "file")
BARE_LINE :: `a line of the form ends in \n alone, and not in \r\n`
@(private = "file")
TOO_MANY :: "a form has at most 1000 fields"
@(private = "file")
BROKEN_ESCAPE :: "the form is not valid percent-encoding"
@(private = "file")
NOT_UTF8 :: "the form is not UTF-8"
@(private = "file")
WRONG_LENGTH :: "a part has another length than its Content-Length says"

// read_multipart takes the whole Content-Type of the request, because the boundary stands there. What it returns points
// into the body and into nothing else, but for a name with an escape.
@(private)
read_multipart :: proc(body: []byte, content_type: string) -> (parts: []Form_Part, problem: string) {
	boundary: string
	if boundary, problem = read_boundary(content_type); problem != "" {
		return
	}
	room: [2 + MOST_BOUNDARY]byte
	mark := room[:2 + len(boundary)]
	copy(mark, "--")
	copy(mark[2:], boundary)
	if !bytes.has_prefix(body, mark) {
		return nil, "a form begins with its boundary, and with nothing before that"
	}
	found: [dynamic]Form_Part
	rest := body[len(mark):] // behind a boundary
	for {
		switch {
		case bytes.has_prefix(rest, {'-', '-'}):
			if behind := string(rest[2:]); behind != "" && behind != "\r\n" {
				return nil, "something stands behind the last boundary"
			}
			return found[:], ""
		case len(rest) < 2:
			return nil, BREAKS_OFF
		case rest[0] == '\n':
			return nil, BARE_LINE
		case rest[0] != '\r' || rest[1] != '\n':
			return nil, NOT_ALONE
		case len(found) == MOST_PARTS:
			return nil, TOO_MANY
		}
		rest = rest[2:]
		size := find_mark(rest, mark)
		switch {
		case size < 0:
			return nil, BREAKS_OFF
		case size > 0 && rest[size - 1] == '\n' && (size == 1 || rest[size - 2] != '\r'):
			return nil, BARE_LINE
		case size < 2 || rest[size - 1] != '\n':
			return nil, NOT_ALONE
		}
		part: Form_Part
		if part, problem = read_part(rest[:size - 2]); problem != "" {
			return nil, problem
		}
		append(&found, part)
		rest = rest[size + len(mark):]
	}
}

// find_mark says where `--boundary` stands next, or -1. It looks at sixteen places at once for the `-` that it begins
// with and for its first other character, as far behind that as it has to be. So a text full of dashes takes no longer.
// And because at least two dashes stand before that character, the whole mark is compared at every third byte at most,
// whatever somebody sends. Only a boundary of nothing but dashes, which nobody has, can be compared at each.
@(private = "file")
find_mark :: proc(text, mark: []byte) -> int {
	STEP :: 16
	other := len(mark) - 1 // when it is made of nothing but dashes
	for c, i in mark {
		if c != '-' {
			other = i
			break
		}
	}
	at := 0
	for dash, letter := simd.u8x16('-'), simd.u8x16(mark[other]); at + other + STEP <= len(text); at += STEP {
		from := raw_data(text[at:])
		both := simd.lanes_eq(intrinsics.unaligned_load((^simd.u8x16)(from)), dash) & simd.lanes_eq(intrinsics.unaligned_load((^simd.u8x16)(from[other:])), letter)
		if simd.reduce_max(both) == 0 {
			continue
		}
		for places := transmute(u16)simd.extract_msbs(both); places != 0; places &= places - 1 {
			place := at + int(intrinsics.count_trailing_zeros(places))
			if bytes.has_prefix(text[place:], mark) {
				return place
			}
		}
	}
	for ; at + len(mark) <= len(text); at += 1 {
		if bytes.has_prefix(text[at:], mark) {
			return at
		}
	}
	return -1
}

// read_boundary takes the boundary out of a Content-Type. Two readers that take another one see other parts, so there is
// one, and nothing else stands next to it: `boundary*0=` of RFC 2231 is another way to say it, for some.
@(private = "file")
read_boundary :: proc(content_type: string) -> (boundary, problem: string) {
	TYPE :: "multipart/form-data"
	SPACE :: " \t"
	if len(content_type) < len(TYPE) || !is_word(content_type[:len(TYPE)], TYPE) {
		return "", "the Content-Type is not multipart/form-data"
	}
	rest := strings.trim_left(content_type[len(TYPE):], SPACE)
	for rest != "" {
		word, _, value := strings.partition(strings.trim_left(rest[1:], SPACE), "=")
		switch {
		case rest[0] != ';' || !is_word(word, "boundary"):
			return "", "behind multipart/form-data the Content-Type says its boundary, and nothing else"
		case boundary != "":
			return "", "the Content-Type has two boundaries"
		}
		is_quoted := strings.has_prefix(value, `"`)
		if is_quoted {
			closed: string
			boundary, closed, rest = strings.partition(value[1:], `"`)
			if closed == "" {
				return "", "the boundary has only one quote"
			}
		} else {
			end := strings.index_any(value, "; \t")
			if end < 0 {
				end = len(value)
			}
			boundary, rest = value[:end], value[end:]
		}
		if len(boundary) < 1 || len(boundary) > MOST_BOUNDARY {
			return "", "a boundary has 1 to 70 characters"
		}
		for c in transmute([]byte)boundary {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '\'', '+', '_', '-', '.':
			case '(', ')', ',', '/', ':', '=', '?', ' ':
				if !is_quoted {
					return "", "a boundary with one of ( ) , / : = ? needs quotes"
				}
			case:
				return "", "the boundary has a character that none can have"
			}
		}
		if boundary[len(boundary) - 1] == ' ' {
			return "", "the boundary ends in a space"
		}
		rest = strings.trim_left(rest, SPACE)
	}
	if boundary == "" {
		return "", "the Content-Type says no boundary"
	}
	return boundary, ""
}

// read_part reads what stands between two boundaries, without the \r\n around it.
@(private = "file")
read_part :: proc(data: []byte) -> (part: Form_Part, problem: string) {
	Header :: enum {Content_Disposition, Content_Type, Content_Transfer_Encoding, Content_Length}
	seen: bit_set[Header]
	length := -1 // that the part says it has
	head := string(data[:min(len(data), MOST_HEADERS)])
	at := 0
	for {
		end := strings.index_byte(head[at:], '\n')
		switch {
		case end < 0 && len(data) > MOST_HEADERS:
			return {}, "the headers of a part have more than 8 KB"
		case end < 0:
			return {}, "an empty line is missing behind the headers of a part"
		case end == 0 || head[at + end - 1] != '\r':
			return {}, BARE_LINE
		}
		line := head[at:][:end - 1]
		at += end + 1
		if line == "" {
			break
		}
		if at < len(head) && (head[at] == ' ' || head[at] == '\t') {
			return {}, "a header of a part goes on in the next line"
		}
		for c in transmute([]byte)line {
			if c < ' ' || c == 0x7f {
				return {}, "a header of a part has a control character"
			}
		}
		name, colon, value := strings.partition(line, ": ")
		if name == "" || colon == "" || value == "" || value[0] == ' ' || value[len(value) - 1] == ' ' {
			return {}, `a header of a part looks like "Content-Type: image/png", with one space`
		}
		header: Header
		switch {
		case is_word(name, "content-disposition"):
			header = .Content_Disposition
		case is_word(name, "content-type"):
			header = .Content_Type
		case is_word(name, "content-transfer-encoding"):
			header = .Content_Transfer_Encoding
		case is_word(name, "content-length"):
			header = .Content_Length
		case:
			// RFC 7578 says to look past any other one (4.8). But nobody may take it for one of those above.
			for c in transmute([]byte)name {
				switch c {
				case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-':
				case:
					return {}, "a header of a part has a name that none can have"
				}
			}
			continue
		}
		if header in seen {
			return {}, "a part has the same header twice"
		}
		seen += {header}
		switch header {
		case .Content_Disposition:
			if part.name, part.filename, problem = read_disposition(value); problem != "" {
				return {}, problem
			}
		case .Content_Type:
			for c in transmute([]byte)value {
				if c >= 0x80 {
					return {}, "the Content-Type of a part has a letter that none can have"
				}
			}
			// Several files of one field were once a form of their own inside of the part, and some readers still open it.
			// Without a boundary nobody can: a browser says multipart/related for a page that it has saved.
			INNER :: "multipart/"
			if len(value) >= len(INNER) && is_word(value[:len(INNER)], INNER) && strings.index_byte(value, ';') >= 0 {
				return {}, "a part has no parts of its own: send each file as a part, with the same name"
			}
			part.content_type = value
		case .Content_Transfer_Encoding:
			if !is_word(value, "binary") && !is_word(value, "8bit") && !is_word(value, "7bit") {
				return {}, "a Content-Transfer-Encoding changes the bytes of a part: send them as they are"
			}
		case .Content_Length: // of OkHttp up to version 4, and of Guzzle
			length = 0
			for c in transmute([]byte)value {
				if c < '0' || c > '9' || length > len(data) {
					return {}, WRONG_LENGTH
				}
				length = length * 10 + int(c - '0')
			}
		}
	}
	if .Content_Disposition not_in seen {
		return {}, "a part has no name"
	}
	part.contents = data[at:]
	if length >= 0 && length != len(part.contents) {
		return {}, WRONG_LENGTH // whoever goes by it sees other parts
	}
	return part, ""
}

// read_disposition reads `form-data; name="photo"; filename="a.png"`, which every browser writes in this way and order.
// A reader that only looks for `name="` finds the one in `filename="` when that comes first.
@(private = "file")
read_disposition :: proc(value: string) -> (name: string, filename: Maybe(string), problem: string) {
	kind, _, rest := strings.partition(value, "; ")
	if kind != "form-data" {
		return "", nil, "the Content-Disposition of a part begins with form-data"
	}
	has_name, has_filename := false, false
	for rest != "" {
		word, _, text := strings.partition(rest, "=")
		switch {
		case word == "name" && has_name, word == "filename" && has_filename:
			return "", nil, "a part has two names or two filenames"
		case word == "filename" && !has_name:
			return "", nil, "a part says its name first, and then its filename"
		case strings.has_prefix(word, "filename*"):
			return "", nil, "filename* is not for forms: send the name as UTF-8 in filename"
		case word != "name" && word != "filename":
			return "", nil, "a part says its name and its filename, in small letters, and nothing else"
		case !strings.has_prefix(text, `"`):
			return "", nil, "a name and a filename need quotes"
		}
		closed: string
		text, closed, rest = strings.partition(text[1:], `"`)
		switch {
		case closed == "":
			return "", nil, "a name or a filename has only one quote"
		case strings.index_byte(text, '\\') >= 0:
			// A browser means the character itself. For others it takes away the meaning of the next one, also of a quote.
			return "", nil, `a name or a filename has a backslash, which not everybody reads in the same way. A quote is %22`
		case !is_plain(text):
			return "", nil, "a name or a filename is not UTF-8, or has a control character"
		case rest == "":
		case !strings.has_prefix(rest, "; "):
			return "", nil, "something stands behind the quotes of a name or a filename"
		case:
			rest = rest[2:]
		}
		text = turn_back(text)
		if word == "name" {
			if text == "" {
				return "", nil, "a part has no name"
			}
			name, has_name = text, true
			continue
		}
		// A browser writes a line break in every name. But a filename goes out again in a header, where none can be.
		if strings.index_any(text, "\r\n") >= 0 {
			return "", nil, "a filename has a line break"
		}
		filename, has_filename = text, true
	}
	if !has_name {
		return "", nil, "a part has no name"
	}
	return
}

// turn_back gives the text that a browser had before it wrote %22 for a quote, and %0D and %0A for the halves of a line
// break. It writes no other escape, so any other % is one that somebody has typed.
@(private = "file")
turn_back :: proc(text: string) -> string {
	escaped :: proc(text: string) -> byte {
		if len(text) >= 3 {
			switch text[:3] {
			case "%22":
				return '"'
			case "%0D":
				return '\r'
			case "%0A":
				return '\n'
			}
		}
		return 0
	}
	count := 0
	for i in 0 ..< len(text) {
		count += int(escaped(text[i:]) != 0)
	}
	if count == 0 {
		return text
	}
	out := make([]byte, len(text) - 2 * count)
	from := 0
	for &c in out {
		c = escaped(text[from:])
		if c != 0 {
			from += 3
		} else {
			c = text[from]
			from += 1
		}
	}
	return string(out)
}

// is_plain says whether a text is UTF-8 without control characters, also without those behind ASCII: some readers see
// the end of a line in U+0085. And without U+FEFF, which says that a text is UTF-8, and which some take away.
@(private = "file")
is_plain :: proc(text: string) -> bool {
	for r in text {
		if r < ' ' || r >= 0x7f && r < 0xa0 || r == 0xfeff {
			return false
		}
	}
	return utf8.valid_string(text)
}

// is_word compares without a difference between large and small letters of ASCII. To strings.equal_fold a K and the sign
// for Kelvin are the same as well, and an s and the long one of old prints. To another reader they are not.
@(private = "file")
is_word :: proc(text, small: string) -> bool {
	if len(text) != len(small) {
		return false
	}
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c != small[i] {
			return false
		}
	}
	return true
}

// read_urlencoded gives a field for each `name=text`. It has no filename and no type.
@(private)
read_urlencoded :: proc(body: []byte) -> (parts: []Form_Part, problem: string) {
	rest := string(body)
	if strings.index_byte(rest, ';') >= 0 {
		return nil, "a ; in a form is written as %3B" // to some readers it separates two fields, as & does
	}
	if !utf8.valid_string(rest) {
		return nil, NOT_UTF8 // also when a character is half written and half escaped, which some readers take apart
	}
	found: [dynamic]Form_Part
	for rest != "" {
		pair: string
		pair, _, rest = strings.partition(rest, "&")
		if pair == "" {
			continue
		}
		if len(found) == MOST_PARTS {
			return nil, TOO_MANY
		}
		name, _, text := strings.partition(pair, "=")
		part: Form_Part
		if part.name, problem = percent_decode(name); problem != "" {
			return nil, problem
		}
		if text, problem = percent_decode(text); problem != "" {
			return nil, problem
		}
		part.contents = transmute([]byte)text
		append(&found, part)
	}
	return found[:], ""
}

// percent_decode takes %E0 for a byte and + for a space, and copies only a text that has one of them. The one in core:net
// takes %% for a %, and a + as it is. The text is UTF-8 already.
@(private = "file")
percent_decode :: proc(text: string) -> (decoded, problem: string) {
	digit :: proc(c: byte) -> (value: byte, ok: bool) {
		switch c {
		case '0' ..= '9':
			return c - '0', true
		case 'a' ..= 'f':
			return c - 'a' + 10, true
		case 'A' ..= 'F':
			return c - 'A' + 10, true
		}
		return
	}
	escapes, spaces := 0, 0
	for c in transmute([]byte)text {
		escapes += int(c == '%')
		spaces += int(c == '+')
	}
	if escapes + spaces == 0 {
		return text, ""
	}
	if 3 * escapes > len(text) {
		return "", BROKEN_ESCAPE
	}
	out := make([]byte, len(text) - 2 * escapes)
	from := 0
	for &c in out {
		c = text[from]
		from += 1
		switch c {
		case '+':
			c = ' '
		case '%':
			high, is_high := digit(text[from])
			low, is_low := digit(text[from + 1])
			if !is_high || !is_low {
				return "", BROKEN_ESCAPE
			}
			c = high << 4 | low
			from += 2
		}
	}
	switch {
	case from < len(text):
		return "", BROKEN_ESCAPE // the last one has less than two digits
	case !utf8.valid_string(string(out)):
		return "", NOT_UTF8
	}
	return string(out), ""
}
