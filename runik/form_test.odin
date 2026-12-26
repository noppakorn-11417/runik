#+build !freestanding
package runik

import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:testing"

// What real clients have sent, byte for byte: the Content-Type in the first line, and the body behind it. The file has a
// zero, a \r\n-- and a byte that is no UTF-8.
@(private = "file")
FROM_CLIENTS := [][]byte {
	#load("forms/browser_multipart.txt"), // Chromium, a <form> without a script
	#load("forms/browser_fetch.txt"), // the same, fetch with a FormData
	#load("forms/curl_f.txt"), // curl 8.7.1 with -F
	#load("forms/node_fetch.txt"), // Node 26.15.1
	#load("forms/httpx.txt"), // httpx 0.28.1 of Python
	#load("forms/browser_urlencoded.txt"), // Chromium, a <form> without a script
}

@(private = "file")
Sent :: struct {name, filename, content_type, contents: string}

@(private = "file")
NO_FILE :: "-"

@(private = "file")
read_form :: proc(content_type: string, body: []byte) -> (parts: []Form_Part, problem: string) {
	if strings.has_prefix(content_type, "multipart/") {
		return read_multipart(body, content_type)
	}
	return read_urlencoded(body)
}

@(private = "file")
expect_parts :: proc(t: ^testing.T, got: []Form_Part, want: []Sent, loc := #caller_location) {
	seen := make([]Sent, len(got))
	for part, i in got {
		seen[i] = {part.name, part.filename.? or_else NO_FILE, part.content_type, string(part.contents)}
	}
	testing.expect_value(t, fmt.tprintf("%q", seen), fmt.tprintf("%q", want), loc)
}

@(private = "file")
is_inside :: proc(body, part: []byte) -> bool {
	from, start := uintptr(raw_data(body)), uintptr(raw_data(part))
	return start >= from && start + uintptr(len(part)) <= from + uintptr(len(body))
}

@(test)
forms_of_real_clients_are_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	FILE :: "\x00\r\n--\xff"
	THAI :: `ภาพ "1".png`
	title, text := Sent{"title", NO_FILE, "", `a "quote" ก`}, Sent{"text", NO_FILE, "", "one\r\ntwo"}
	bare, photo := Sent{"text", NO_FILE, "", "one\ntwo"}, Sent{"photo", THAI, "image/png", FILE}
	want := [][]Sent {
		{title, text, {"done", NO_FILE, "", "on"}, {"count", NO_FILE, "", ""}, photo, {"none", "", "application/octet-stream", ""}},
		{title, text, photo},
		{title, bare, {"photo", "ภาพ.png", "image/png", FILE}},
		{title, text, photo},
		{title, bare, photo},
		{
			{"title", NO_FILE, "", "สวัสดี & 100%"},
			text,
			{"done", NO_FILE, "", "on"},
			{"count", NO_FILE, "", ""},
			{"tags", NO_FILE, "", "x"},
			{"tags", NO_FILE, "", "y z"},
		},
	}
	for sent, i in FROM_CLIENTS {
		type, _, body := bytes.partition(sent, {'\n'})
		parts, problem := read_form(string(type), body)
		testing.expect_value(t, problem, "")
		expect_parts(t, parts, want[i])
		if i == len(FROM_CLIENTS) - 1 {
			break
		}
		for part in parts {
			testing.expectf(t, is_inside(body, part.contents), "the contents of %s are a copy", part.name)
			testing.expectf(t, is_inside(body, transmute([]byte)part.name), "the name %s is a copy", part.name)
		}
	}
}

@(test)
a_form_that_breaks_off_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for sent in FROM_CLIENTS {
		type, _, body := bytes.partition(sent, {'\n'})
		whole, _ := read_form(string(type), body)
		for size in 0 ..< len(body) {
			parts, problem := read_form(string(type), body[:size])
			if strings.has_prefix(string(type), "multipart/") {
				// Without its last \r\n it is still whole.
				testing.expectf(t, (problem == "") == (size == len(body) - 2), "%s, the first %d of %d bytes: %q", type, size, len(body), problem)
				continue
			}
			// Nothing in this one says where it ends. So what is there is what was sent, up to the last field.
			if problem != "" {
				last := string(body[max(size - 2, 0):size])
				is_cut_escape := strings.index_byte(last, '%') >= 0
				testing.expectf(t, is_cut_escape == (problem == "the form is not valid percent-encoding"), "the first %d bytes: %s", size, problem)
				testing.expectf(t, is_cut_escape || problem == "the form is not UTF-8", "the first %d bytes: %s", size, problem)
				continue
			}
			testing.expectf(t, len(parts) <= len(whole), "the first %d bytes have %d fields", size, len(parts))
			for part, i in parts {
				is_last := i == len(parts) - 1
				testing.expectf(t, part.name == whole[i].name || is_last && strings.has_prefix(whole[i].name, part.name), "the first %d bytes: %q", size, part.name)
				testing.expectf(t, string(part.contents) == string(whole[i].contents) || is_last && bytes.has_prefix(whole[i].contents, part.contents), "the first %d bytes: %q", size, part.contents)
			}
		}
	}
}

// lines makes the bytes of a form out of a text that somebody can read: ¶ is \r\n, ↓ is \n and ← is \r.
@(private = "file")
lines :: proc(text: string) -> []byte {
	whole, _ := strings.replace_all(text, "¶", "\r\n")
	whole, _ = strings.replace_all(whole, "↓", "\n")
	whole, _ = strings.replace_all(whole, "←", "\r")
	return transmute([]byte)whole
}

@(private = "file")
OF_B :: "multipart/form-data; boundary=b"

@(test)
what_no_browser_sends_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	BREAKS_OFF :: "the form breaks off before its last boundary"
	NOT_ALONE :: `a boundary needs a line of its own, with \r\n before it and behind it`
	BARE_LINE :: `a line of the form ends in \n alone, and not in \r\n`
	NOT_FIRST :: "a form begins with its boundary, and with nothing before that"
	BEHIND :: "something stands behind the last boundary"
	NO_EMPTY_LINE :: "an empty line is missing behind the headers of a part"
	NO_NAME :: "a part has no name"
	TWICE :: "a part has the same header twice"
	LOOKS_LIKE :: `a header of a part looks like "Content-Type: image/png", with one space`
	NO_HEADER :: "a header of a part has a name that none can have"
	LENGTH :: "a part has another length than its Content-Length says"
	NO_FORM_DATA :: "the Content-Disposition of a part begins with form-data"
	TWO_NAMES :: "a part has two names or two filenames"
	STAR :: "filename* is not for forms: send the name as UTF-8 in filename"
	ONLY_NAMES :: "a part says its name and its filename, in small letters, and nothing else"
	NEEDS_QUOTES :: "a name and a filename need quotes"
	BACKSLASH :: "a name or a filename has a backslash, which not everybody reads in the same way. A quote is %22"
	NOT_PLAIN :: "a name or a filename is not UTF-8, or has a control character"
	CONTROL :: "a header of a part has a control character"
	CHANGES :: "a Content-Transfer-Encoding changes the bytes of a part: send them as they are"
	INNER :: "a part has no parts of its own: send each file as a part, with the same name"

	A :: `--b¶Content-Disposition: form-data; name="a"¶¶1¶`
	for c in ([][2]string {
			// Around the parts
			{"", NOT_FIRST},
			{"¶", NOT_FIRST},
			{"¶" + A + "--b--¶", NOT_FIRST},
			{"for old readers¶" + A + "--b--¶", NOT_FIRST},
			{" " + A + "--b--¶", NOT_FIRST},
			{"--c--¶", NOT_FIRST},
			{"--B--¶", NOT_FIRST},
			{"--b", BREAKS_OFF},
			{"--b-", BREAKS_OFF},
			{"--b¶", BREAKS_OFF},
			{A, BREAKS_OFF},
			{A + "--b", BREAKS_OFF},
			{A + "--b-", BREAKS_OFF},
			{A + "--b¶", BREAKS_OFF},
			{A + "--B--¶", BREAKS_OFF},
			{A + "--b--¶¶", BEHIND},
			{A + "--b--¶ ", BEHIND},
			{A + "--b--←", BEHIND},
			{A + "--b--↓", BEHIND},
			{A + "--b-- ¶", BEHIND},
			{A + "--b---¶", BEHIND},
			{A + "--b--¶for old readers", BEHIND},
			{A + "--b--" + A + "--b--¶", BEHIND},
			{A + "--b--¶" + A + "--b--¶", BEHIND},
			{"--b--¶" + A + "--b--¶", BEHIND},

			// A boundary that is one for some and not for others
			{`--b ¶Content-Disposition: form-data; name="a"¶¶1¶--b--¶`, NOT_ALONE},
			{"--b	¶Content-Disposition: form-data; name=\"a\"¶¶1¶--b--¶", NOT_ALONE},
			{A + "--b ¶--b--¶", NOT_ALONE},
			{A + "--bc¶--b--¶", NOT_ALONE},
			{A + "--b-c¶--b--¶", NOT_ALONE},
			{A + "--b←--b--¶", NOT_ALONE},
			{"--b¶--b--¶", NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶1--b--¶`, NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶1¶ --b--¶`, NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶1¶---b--¶`, NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶1←--b--¶`, NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶1 --b 2¶--b--¶`, NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="--b"¶¶1¶--b--¶`, NOT_ALONE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶--b--¶`, NO_EMPTY_LINE},

			// Lines
			{`--b↓Content-Disposition: form-data; name="a"¶¶1¶--b--¶`, BARE_LINE},
			{`--b¶Content-Disposition: form-data; name="a"↓¶1¶--b--¶`, BARE_LINE},
			{`--b¶Content-Disposition: form-data; name="a"¶↓1¶--b--¶`, BARE_LINE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶1↓--b--¶`, BARE_LINE},
			{`--b¶Content-Disposition: form-data; name="a"¶¶↓--b--¶`, BARE_LINE},
			{A + "--b↓--b--¶", BARE_LINE},
			{"--b¶↓--b--¶", BARE_LINE},
			{"--b¶↓¶--b--¶", BARE_LINE},
			{`--b¶Content-Disposition: form-data;¶ name="a"¶¶1¶--b--¶`, "a header of a part goes on in the next line"},
			{"--b¶Content-Disposition: form-data; name=\"a\"¶	; filename=\"c\"¶¶1¶--b--¶", "a header of a part goes on in the next line"},
			{`--b¶Content-Disposition: form-data; name="a"¶--b--¶`, NO_EMPTY_LINE},
			{`--b¶Content-Disposition: form-data; name="a"¶1¶--b--¶`, NO_EMPTY_LINE},

			// Headers
			{"--b¶¶1¶--b--¶", NO_NAME},
			{"--b¶Content-Type: text/plain¶¶1¶--b--¶", NO_NAME},
			{`--b¶Content-Disposition: form-data; name="a"¶content-disposition: form-data; name="a"¶¶1¶--b--¶`, TWICE},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Type: text/plain¶Content-Type: text/plain¶¶1¶--b--¶`, TWICE},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Transfer-Encoding: 8bit¶CONTENT-TRANSFER-ENCODING: 8bit¶¶1¶--b--¶`, TWICE},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Transfer-Encoding: base64¶¶MQ==¶--b--¶`, CHANGES},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Transfer-Encoding: Quoted-Printable¶¶=31¶--b--¶`, CHANGES},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Transfer-Encoding: binary, base64¶¶1¶--b--¶`, CHANGES},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: 0¶¶1¶--b--¶`, LENGTH},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: 2¶¶1¶--b--¶`, LENGTH},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: 18446744073709551617¶¶1¶--b--¶`, LENGTH},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: +1¶¶1¶--b--¶`, LENGTH},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: 1, 1¶¶1¶--b--¶`, LENGTH},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: 1¶content-length: 1¶¶1¶--b--¶`, TWICE},
			{`--b¶Content-Disposition : form-data; name="a"¶¶1¶--b--¶`, NO_HEADER},
			{`--b¶Content-Disposition: form-data; name="a"¶X_Other: 1¶¶1¶--b--¶`, NO_HEADER},
			{`--b¶Content-Disposition: form-data; name="a"¶: 1¶¶1¶--b--¶`, LOOKS_LIKE},
			{"--b¶Content-Di\u017fposition: form-data; name=\"a\"¶¶1¶--b--¶", NO_HEADER},
			{`--b¶Content-Disposition:form-data; name="a"¶¶1¶--b--¶`, LOOKS_LIKE},
			{`--b¶Content-Disposition:  form-data; name="a"¶¶1¶--b--¶`, LOOKS_LIKE},
			{`--b¶Content-Disposition: form-data; name="a" ¶¶1¶--b--¶`, LOOKS_LIKE},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Type: ¶¶1¶--b--¶`, LOOKS_LIKE},
			{`--b¶Content-Disposition¶¶1¶--b--¶`, LOOKS_LIKE},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Type: ภาพ/png¶¶1¶--b--¶`, "the Content-Type of a part has a letter that none can have"},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Type: Multipart/mixed; boundary=c¶¶--c--¶--b--¶`, INNER},
			{"--b¶Content-Disposition: form-data; name=\"a\"¶Content-Type: text/\x00plain¶¶1¶--b--¶", CONTROL},

			// The name and the filename
			{`--b¶Content-Disposition: form-data¶¶1¶--b--¶`, NO_NAME},
			{`--b¶Content-Disposition: form-data; name=""¶¶1¶--b--¶`, NO_NAME},
			{`--b¶Content-Disposition: attachment; name="a"¶¶1¶--b--¶`, NO_FORM_DATA},
			{`--b¶Content-Disposition: Form-Data; name="a"¶¶1¶--b--¶`, NO_FORM_DATA},
			{`--b¶Content-Disposition: form-data;name="a"¶¶1¶--b--¶`, NO_FORM_DATA},
			{`--b¶Content-Disposition: form-data; name="a"; name="b"¶¶1¶--b--¶`, TWO_NAMES},
			{`--b¶Content-Disposition: form-data; name="a"; filename="c"; filename="d"¶¶1¶--b--¶`, TWO_NAMES},
			{`--b¶Content-Disposition: form-data; filename="a"; name="b"¶¶1¶--b--¶`, "a part says its name first, and then its filename"},
			{`--b¶Content-Disposition: form-data; name="a"; filename*=UTF-8''%E0%B8%81¶¶1¶--b--¶`, STAR},
			{`--b¶Content-Disposition: form-data; name="a"; filename="c"; filename*=UTF-8''d¶¶1¶--b--¶`, STAR},
			{`--b¶Content-Disposition: form-data; name="a"; filename*0="c"¶¶1¶--b--¶`, STAR},
			{`--b¶Content-Disposition: form-data; name*="a"¶¶1¶--b--¶`, ONLY_NAMES},
			{`--b¶Content-Disposition: form-data; Name="a"¶¶1¶--b--¶`, ONLY_NAMES},
			{`--b¶Content-Disposition: form-data; name ="a"¶¶1¶--b--¶`, ONLY_NAMES},
			{`--b¶Content-Disposition: form-data; name="a"; size="1"¶¶1¶--b--¶`, ONLY_NAMES},
			{`--b¶Content-Disposition: form-data; name="a"; FILENAME="c"¶¶1¶--b--¶`, ONLY_NAMES},
			{`--b¶Content-Disposition: form-data;  name="a"¶¶1¶--b--¶`, ONLY_NAMES},
			{`--b¶Content-Disposition: form-data; name=a¶¶1¶--b--¶`, NEEDS_QUOTES},
			{`--b¶Content-Disposition: form-data; name='a'¶¶1¶--b--¶`, NEEDS_QUOTES},
			{`--b¶Content-Disposition: form-data; name¶¶1¶--b--¶`, NEEDS_QUOTES},
			{`--b¶Content-Disposition: form-data; name="a"; filename=c¶¶1¶--b--¶`, NEEDS_QUOTES},
			{`--b¶Content-Disposition: form-data; name="a¶¶1¶--b--¶`, "a name or a filename has only one quote"},
			{`--b¶Content-Disposition: form-data; name="a\"; filename=\"c"¶¶1¶--b--¶`, BACKSLASH},
			{`--b¶Content-Disposition: form-data; name="a\b"¶¶1¶--b--¶`, BACKSLASH},
			{`--b¶Content-Disposition: form-data; name="a"; filename="C:\a.png"¶¶1¶--b--¶`, BACKSLASH},
			{`--b¶Content-Disposition: form-data; name="a"b"¶¶1¶--b--¶`, "something stands behind the quotes of a name or a filename"},
			{`--b¶Content-Disposition: form-data; name="a";¶¶1¶--b--¶`, "something stands behind the quotes of a name or a filename"},
			{`--b¶Content-Disposition: form-data; name="a";filename="c"¶¶1¶--b--¶`, "something stands behind the quotes of a name or a filename"},
			{"--b¶Content-Disposition: form-data; name=\"\xff\"¶¶1¶--b--¶", NOT_PLAIN},
			{"--b¶Content-Disposition: form-data; name=\"a\"; filename=\"\xe0\xb8\"¶¶1¶--b--¶", NOT_PLAIN},
			{"--b¶Content-Disposition: form-data; name=\"a\u0085b\"¶¶1¶--b--¶", NOT_PLAIN},
			{"--b¶Content-Disposition: form-data; name=\"\ufeffa\"¶¶1¶--b--¶", NOT_PLAIN},
			{"--b¶Content-Disposition: form-data; name=\"a\x00\"¶¶1¶--b--¶", CONTROL},
			{"--b¶Content-Disposition: form-data; name=\"a	b\"¶¶1¶--b--¶", CONTROL},
			{"--b¶Content-Disposition: form-data; name=\"a\x7f\"¶¶1¶--b--¶", CONTROL},
			{`--b¶Content-Disposition: form-data; name="a←b"¶¶1¶--b--¶`, CONTROL},
			{`--b¶Content-Disposition: form-data; name="a"; filename="c%0D%0Ad"¶¶1¶--b--¶`, "a filename has a line break"},
			{`--b¶Content-Disposition: form-data; name="a"; filename="c%0Ad"¶¶1¶--b--¶`, "a filename has a line break"},
		}) {
		parts, problem := read_multipart(lines(c[0]), OF_B)
		testing.expectf(t, problem == c[1] && parts == nil, "%s\nexpected %q, got %q and %d parts", c[0], c[1], problem, len(parts))
	}
}

@(test)
one_boundary_stands_in_the_content_type :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	LONG :: "a234567890b234567890c234567890d234567890e234567890f234567890g234567890"
	NEEDS_QUOTES :: "a boundary with one of ( ) , / : = ? needs quotes"
	NONE_CAN_HAVE :: "the boundary has a character that none can have"
	NOTHING_ELSE :: "behind multipart/form-data the Content-Type says its boundary, and nothing else"
	NO_FORM :: "the Content-Type is not multipart/form-data"
	for c in ([][3]string { // the Content-Type, the boundary in it, and the problem
			{`multipart/form-data; boundary=b`, "b", ""},
			{`multipart/form-data;boundary=b`, "b", ""},
			{"multipart/form-data \t; \t boundary=b \t", "b", ""},
			{`Multipart/Form-Data; Boundary=Ab`, "Ab", ""},
			{`multipart/form-data; boundary="b"`, "b", ""},
			{`multipart/form-data; boundary="'()+_,-./:=? b"`, "'()+_,-./:=? b", ""},
			{`multipart/form-data; boundary='+_-.b`, "'+_-.b", ""},
			{`multipart/form-data; boundary=---`, "---", ""},
			{`multipart/form-data; boundary=` + LONG, LONG, ""},
			{`multipart/form-data; boundary="` + LONG + `"`, LONG, ""},
			{`multipart/form-data; boundary=` + LONG + "h", "", "a boundary has 1 to 70 characters"},
			{`multipart/form-data; boundary="` + LONG + `h"`, "", "a boundary has 1 to 70 characters"},
			{`multipart/form-data; boundary=`, "", "a boundary has 1 to 70 characters"},
			{`multipart/form-data; boundary=""`, "", "a boundary has 1 to 70 characters"},
			{`multipart/form-data`, "", "the Content-Type says no boundary"},
			{`multipart/form-data;`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary=b;`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary`, "", "a boundary has 1 to 70 characters"},
			{`multipart/form-data; boundary=b; boundary=b`, "", "the Content-Type has two boundaries"},
			{`multipart/form-data; boundary=b; BOUNDARY="c"`, "", "the Content-Type has two boundaries"},
			{`multipart/form-data; charset=utf-8; boundary=b`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary=b; charset=utf-8`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary*=utf-8''b`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary*0=b`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary =b`, "", NOTHING_ELSE},
			{`multipart/form-data boundary=b`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary=a b`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary="b"c`, "", NOTHING_ELSE},
			{`multipart/form-data; boundary= b`, "", "a boundary has 1 to 70 characters"},
			{`multipart/form-data; boundary="b`, "", "the boundary has only one quote"},
			{`multipart/form-data; boundary="b "`, "", "the boundary ends in a space"},
			{`multipart/form-data; boundary=b, multipart/form-data; boundary=c`, "", NEEDS_QUOTES},
			{`multipart/form-data; boundary==b`, "", NEEDS_QUOTES},
			{`multipart/form-data; boundary=b"`, "", NONE_CAN_HAVE},
			{`multipart/form-data; boundary="a\"b"`, "", NONE_CAN_HAVE},
			{`multipart/form-data; boundary="a;b"`, "", NONE_CAN_HAVE},
			{`multipart/form-data; boundary=ก`, "", NONE_CAN_HAVE},
			{"multipart/form-data; boundary=\"a\rb\"", "", NONE_CAN_HAVE},
			{`multipart/form-data2; boundary=b`, "", NOTHING_ELSE},
			{`multipart/mixed; boundary=b`, "", NO_FORM},
			{`application/x-www-form-urlencoded`, "", NO_FORM},
			{``, "", NO_FORM},
		}) {
		body := fmt.aprintf("--%s\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--%s--\r\n", c[1], c[1])
		parts, problem := read_multipart(transmute([]byte)body, c[0])
		testing.expectf(t, problem == c[2], "%q: expected %q, got %q", c[0], c[2], problem)
		if c[2] == "" {
			expect_parts(t, parts, {{"a", NO_FILE, "", "1"}})
		}
	}
}

@(test)
a_form_may_look_strange :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([]struct {body: string, want: []Sent} {
			{"--b--¶", {}}, // a form without a field
			{"--b--", {}},
			{`--b¶Content-Disposition: form-data; name="a"¶¶¶--b--`, {{"a", NO_FILE, "", ""}}},
			{`--b¶Content-Disposition: form-data; name="a"¶¶¶¶--b--`, {{"a", NO_FILE, "", "\r\n"}}},
			// Nearly a boundary, and what was one to somebody who only looks at the lines
			{`--b¶Content-Disposition: form-data; name="a"¶¶--¶-b¶--B¶- -b--¶--¶--b--`, {{"a", NO_FILE, "", "--\r\n-b\r\n--B\r\n- -b--\r\n--"}}},
			{`--b¶Content-Disposition: form-data; name="a"¶¶Content-Type: text/html¶¶2↓3←4¶--b--`, {{"a", NO_FILE, "", "Content-Type: text/html\r\n\r\n2\n3\r4"}}},
			// Any order and any letters in the names of headers, and the encodings that change nothing
			{`--b¶CONTENT-TYPE: Text/Plain; charset="utf-8"¶content-transfer-encoding: BINARY¶content-disposition: form-data; name="a"; filename="c"¶¶1¶--b--`, {{"a", "c", `Text/Plain; charset="utf-8"`, "1"}}},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Transfer-Encoding: 7bit¶¶1¶--b¶Content-Disposition: form-data; name="a"¶Content-Transfer-Encoding: 8bit¶¶2¶--b--`, {{"a", NO_FILE, "", "1"}, {"a", NO_FILE, "", "2"}}},
			// OkHttp and Guzzle count the bytes of each part, and a header that nobody knows changes nothing.
			{`--b¶Content-Disposition: form-data; name="a"; filename="c"¶Content-Type: image/png¶Content-Length: 4¶¶1¶2¶--b--`, {{"a", "c", "image/png", "1\r\n2"}}},
			{`--b¶Content-Disposition: form-data; name="a"¶Content-Length: 0¶¶¶--b--`, {{"a", NO_FILE, "", ""}}},
			{`--b¶X-Other: name="b"¶Content-Disposition: form-data; name="a"¶X-Other: 2¶MIME-Version: 1.0¶¶1¶--b--`, {{"a", NO_FILE, "", "1"}}},
			// A page that a browser has saved
			{`--b¶Content-Disposition: form-data; name="a"; filename="c.mhtml"¶Content-Type: multipart/related¶¶1¶--b--`, {{"a", "c.mhtml", "multipart/related", "1"}}},
			// In quotes everything is only a character
			{`--b¶Content-Disposition: form-data; name="a; filename=c: 'd', e="; filename="../f; name=g"¶¶1¶--b--`, {{"a; filename=c: 'd', e=", "../f; name=g", "", "1"}}},
			// Three escapes, and nothing else that looks like one
			{`--b¶Content-Disposition: form-data; name="%22a%0D%0Ab%22"; filename="%22%22"¶¶1¶--b--`, {{"\"a\r\nb\"", `""`, "", "1"}}},
			{`--b¶Content-Disposition: form-data; name="100%"; filename="%25%2%0d%41+%"¶¶1¶--b--`, {{"100%", "%25%2%0d%41+%", "", "1"}}},
			{`--b¶Content-Disposition: form-data; name="%2522%%22%2"¶¶1¶--b--`, {{`%2522%"%2`, NO_FILE, "", "1"}}},
			{`--b¶Content-Disposition: form-data; name="ชื่อ 🥚"; filename="ภาพ.png"¶¶1¶--b--`, {{"ชื่อ 🥚", "ภาพ.png", "", "1"}}},
		}) {
		parts, problem := read_multipart(lines(c.body), OF_B)
		testing.expectf(t, problem == "", "%s: %s", c.body, problem)
		expect_parts(t, parts, c.want)
	}
}

// The reader looks at sixteen places at once, and at the last ones by themselves. So a boundary is tried at each of them.
@(test)
a_boundary_is_found_wherever_it_stands :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for boundary in ([]string{"b", "-", "---", "----WebKitFormBoundaryq2Ieec6rnohklb84", "a--a--a--b"}) {
		type := fmt.aprintf("multipart/form-data; boundary=%s", boundary)
		// The second one is as near to the boundary as it can be.
		nearly := fmt.aprintf("--%s", boundary)
		nearly = nearly[:len(nearly) - 1]
		for around in ([]string{"x", nearly}) {
			for size in 0 ..= 100 {
				contents := strings.repeat(around, size / len(around) + 1)[:size]
				if strings.contains(fmt.tprintf("%s\r", contents), fmt.tprintf("--%s", boundary)) {
					continue // a row of dashes that is the boundary itself
				}
				head := fmt.aprintf("--%s\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n", boundary)
				body := fmt.aprintf("%s%s\r\n--%s--\r\n", head, contents, boundary)
				parts, problem := read_multipart(transmute([]byte)body, type)
				if !testing.expectf(t, problem == "" && len(parts) == 1 && string(parts[0].contents) == contents, "%d bytes in front of %s: %q", size, boundary, problem) {
					return // the other places would only say the same
				}

				body = fmt.aprintf("%s%s--%s %s\r\n--%s--\r\n", head, contents, boundary, contents, boundary)
				_, problem = read_multipart(transmute([]byte)body, type)
				if !testing.expectf(t, problem != "", "%d bytes in front of a hidden %s, and nobody sees it", size, boundary) {
					return
				}
			}
		}
	}
}

@(test)
a_form_has_its_limits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	of_parts :: proc(count: int) -> []byte {
		return lines(fmt.aprintf("%s--b--", strings.repeat(`--b¶Content-Disposition: form-data; name="a"¶¶1¶`, count)))
	}
	parts, problem := read_multipart(of_parts(1000), OF_B)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(parts), 1000)
	_, problem = read_multipart(of_parts(1001), OF_B)
	testing.expect_value(t, problem, "a form has at most 1000 fields")

	parts, problem = read_urlencoded(transmute([]byte)strings.repeat("a&&", 1000))
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(parts), 1000)
	_, problem = read_urlencoded(transmute([]byte)strings.repeat("a&&", 1001))
	testing.expect_value(t, problem, "a form has at most 1000 fields")

	with_head :: proc(size: int) -> []byte {
		AROUND :: "Content-Disposition: form-data; name=\"\"\r\n\r\n"
		return transmute([]byte)fmt.aprintf("--b\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n--b--", strings.repeat("a", size - len(AROUND)), strings.repeat("1", 9000))
	}
	parts, problem = read_multipart(with_head(8192), OF_B)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(parts), 1)
	for size in ([]int{8193, 8194, 10_000}) {
		_, problem = read_multipart(with_head(size), OF_B)
		testing.expect_value(t, problem, "the headers of a part have more than 8 KB")
	}
}

@(test)
a_urlencoded_form_is_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	field :: proc(name, contents: string) -> Sent {
		return {name, NO_FILE, "", contents}
	}
	for c in ([]struct {body: string, want: []Sent} {
			{"", {}},
			{"&&&", {}},
			{"a=1", {field("a", "1")}},
			{"&a=1&&b=2&", {field("a", "1"), field("b", "2")}},
			{"a&b=&=c&=", {field("a", ""), field("b", ""), field("", "c"), field("", "")}},
			{"a=1=2&a=%3D%26", {field("a", "1=2"), field("a", "=&")}},
			{"a+b=+c+%2B%20", {field("a b", " c + ")}},
			{"%e0%B8%81=%25%00", {field("ก", "%\x00")}},
			{"ก=🥚", {field("ก", "🥚")}},
		}) {
		parts, problem := read_urlencoded(transmute([]byte)c.body)
		testing.expectf(t, problem == "", "%s: %s", c.body, problem)
		expect_parts(t, parts, c.want)
	}
	for c in ([][2]string {
			{"a=%", "the form is not valid percent-encoding"},
			{"a=%4", "the form is not valid percent-encoding"},
			{"a=1%4", "the form is not valid percent-encoding"},
			{"a=%4&b=1", "the form is not valid percent-encoding"},
			{"a=%%41", "the form is not valid percent-encoding"},
			{"a=%%", "the form is not valid percent-encoding"},
			{"a=1%%2", "the form is not valid percent-encoding"},
			{"a=%4g", "the form is not valid percent-encoding"},
			{"a=%0x41", "the form is not valid percent-encoding"},
			{"a=%+1", "the form is not valid percent-encoding"},
			{"%zz=1", "the form is not valid percent-encoding"},
			{"a=%u0E01", "the form is not valid percent-encoding"},
			{"a=%FF", "the form is not UTF-8"},
			{"%E0%B8=1", "the form is not UTF-8"},
			{"a=\xe0\xb8", "the form is not UTF-8"},
			{"a=%E0%B8\x81", "the form is not UTF-8"},
			{"a=%ED%A0%80", "the form is not UTF-8"},
			{"a=1;b=2", "a ; in a form is written as %3B"},
		}) {
		parts, problem := read_urlencoded(transmute([]byte)c[0])
		testing.expectf(t, problem == c[1] && parts == nil, "%q: expected %q, got %q", c[0], c[1], problem)
	}
	body := transmute([]byte)string("name=as+it+is&plain=text")
	parts, _ := read_urlencoded(body)
	testing.expect(t, is_inside(body, parts[1].contents), "a text without an escape is a copy")
}
