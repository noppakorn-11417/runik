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

// harmless_type is the type that a file goes out with. No page can load a script that says it is a plain text. A browser takes the
// last one of several types, so what stands behind the first `;` stays away when it has a comma in it. To a browser
// `image/png; a=b, text/html` is a page. But `video/webm;codecs=vp8,opus` is what it says itself about a film that it has recorded.
// And a proxy takes no header without an end.
@(private = "file")
harmless_type :: proc(said: string) -> string {
	kind, _, parameters := strings.partition(said, ";")
	kind, parameters = strings.to_lower(strings.trim_space(kind)), strings.trim_space(parameters)
	first, slash, second := strings.partition(kind, "/")
	if slash == "" || !http.headers_valid_key(first) || !http.headers_valid_key(second) || !fits_in_header(parameters) || len(said) > MOST_NAME {
		return ANY_BYTES
	}
	if first == "multipart" {
		return ANY_BYTES // each of its parts has a type of its own, and some browsers open them
	}
	switch second {
	case "jscript", "livescript":
		return PLAIN_TEXT
	}
	if strings.contains(second, "javascript") || strings.contains(second, "ecmascript") {
		return PLAIN_TEXT
	}
	if parameters == "" || strings.index_byte(parameters, ',') >= 0 {
		return kind
	}
	return fmt.aprintf("%s; %s", kind, parameters)
}

@(private)
PLAIN_TEXT :: "text/plain; charset=utf-8"

// is_no_page is for the types that no browser shows as a page with the scripts in it. Every other one goes into a sandbox, also
// one that nobody has thought of: XML alone has many names, and text/xsl is one of them.
@(private)
is_no_page :: proc(content: string) -> bool {
	kind, _, _ := strings.partition(content, ";")
	first, _, second := strings.partition(kind, "/")
	switch first {
	case "image", "audio", "video", "font":
		return !strings.has_suffix(second, "xml")
	}
	switch kind {
	case "text/plain", "text/csv", "application/json", "application/pdf", ANY_BYTES:
		return true
	}
	return false
}

// MOST_NAME is how many bytes of a name go out, and of a type. No disk keeps a longer name.
@(private = "file")
MOST_NAME :: 255

// disposition has a browser save the file under this name. What is not a plain letter goes out twice: with a _ in its place, for
// whoever reads only that, and as RFC 8187 says. What means something else in a path is a _ in both, and so is what turns the
// letters behind it around: with that a program can look like a photo.
@(private = "file")
disposition :: proc(name: string) -> string {
	plain, exact := strings.builder_make(), strings.builder_make()
	is_plain := !strings.contains(name, "=?") // to some browsers =?utf-8?B?YS5leGU=?= is a.exe, as in a mail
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
