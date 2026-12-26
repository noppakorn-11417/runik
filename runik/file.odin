#+build !freestanding
package runik

import "core:fmt"
import http "http"
import "core:strings"
import "core:unicode/utf8"

// A runik.File as a whole answer. Most of them are from somebody else, who can have put anything into them. So a browser never
// guesses what one is, and nothing in it runs in the name of the app: whoever may upload a photo could upload a page
// otherwise, and it would do what it likes with the login of everybody who opens it.

// answer_file takes a file apart: its bytes are the body, and its type and its name go into headers. A type that is none is
// that of any bytes. The handler is not at fault for what a client has said.
@(private)
answer_file :: proc(t: ^Turn, file: ^File) {
	t.out.is_file = true
	t.out.page, t.out.content = string(file.contents), harmless_type(file.content_type.? or_else "")
	if name := file.filename.? or_else ""; name != "" {
		headers := make([dynamic][2]string, 0, len(t.out.headers) + 1)
		append(&headers, ..t.out.headers)
		append(&headers, [2]string{"content-disposition", disposition(name)})
		t.out.headers = headers[:]
	}
}

@(private = "file")
ANY_BYTES :: "application/octet-stream"

// harmless_type is the type that a file goes out with. No page can load a script that says it is a plain text.
@(private = "file")
harmless_type :: proc(said: string) -> string {
	kind, _, parameters := strings.partition(said, ";")
	kind, parameters = strings.to_lower(strings.trim_space(kind)), strings.trim_space(parameters)
	first, slash, second := strings.partition(kind, "/")
	if slash == "" || !http.headers_valid_key(first) || !http.headers_valid_key(second) || !fits_in_header(parameters) {
		return ANY_BYTES
	}
	switch second {
	case "jscript", "livescript":
		return PLAIN_TEXT
	}
	if strings.contains(second, "javascript") || strings.contains(second, "ecmascript") {
		return PLAIN_TEXT
	}
	return fmt.aprintf("%s; %s", kind, parameters) if parameters != "" else kind
}

@(private)
PLAIN_TEXT :: "text/plain; charset=utf-8"

// runs_scripts is for the types that a browser shows as a page, with the scripts in it.
@(private)
runs_scripts :: proc(content: string) -> bool {
	kind, _, _ := strings.partition(content, ";")
	return kind == "text/html" || strings.has_suffix(kind, "/xml") || strings.has_suffix(kind, "+xml")
}

// MOST_NAME is how many bytes of a name go out. No disk keeps a longer one.
@(private = "file")
MOST_NAME :: 255

// disposition has a browser save the file under this name. What is not a plain letter goes out twice: with a _ in its place, for
// whoever reads only that, and as RFC 8187 says. What means something else in a path is a _ in both, and so is what turns the
// letters behind it around: with that a program can look like a photo.
@(private = "file")
disposition :: proc(name: string) -> string {
	plain, exact := strings.builder_make(), strings.builder_make()
	is_plain := true
	for r, i in name {
		size := utf8.rune_size(r)
		if i + size > MOST_NAME {
			break
		}
		switch r {
		case '/', '\\', 0 ..< 0x20, 0x7f ..< 0xa0, 0x202a ..= 0x202e, 0x2066 ..= 0x2069, utf8.RUNE_ERROR:
			strings.write_byte(&plain, '_')
			strings.write_byte(&exact, '_')
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_', '~', '!', '#', '$', '&', '+', '^', '`', '|':
			strings.write_rune(&plain, r)
			strings.write_rune(&exact, r)
		case ' ', '(', ')', ',', ';', ':', '=', '@', '[', ']', '{', '}', '<', '>', '?', '*', '\'':
			strings.write_rune(&plain, r)
			fmt.sbprintf(&exact, "%%%02X", int(r))
		case:
			is_plain = false // a quote, a % and all letters outside of ASCII
			strings.write_byte(&plain, '_')
			bytes, count := utf8.encode_rune(r)
			for b in bytes[:count] {
				fmt.sbprintf(&exact, "%%%02X", b)
			}
		}
	}
	if is_plain {
		return fmt.aprintf(`attachment; filename="%s"`, strings.to_string(plain))
	}
	return fmt.aprintf(`attachment; filename="%s"; filename*=UTF-8''%s`, strings.to_string(plain), strings.to_string(exact))
}
