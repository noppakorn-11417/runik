#+build !freestanding
package runik

// What a request and its answer say besides their bodies.
//
// A field of an input with the tag `from:"header"` comes in the header that is called like it. In what a handler returns
// such a field goes out as a header, and the body is the field with `from:"body"`, or else all the other fields together:
//
//	{etag = `"v5"`, note = note}      is what the handler returns, and what a story has
//	ETag: "v5"                        goes out as a header
//	{"id":5,"title":"eggs"}           is the body
//
// What is the same in every answer stands in the contract alone, and the handler does not know of it.

import "base:runtime"
import "core:fmt"
import http "http"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// Request_Headers is where they are: in the request itself, or in a list of names and values. A WebSocket keeps those that
// its messages need, because the request is over by then.
@(private)
Request_Headers :: union {
	^http.Headers,
	[][2]string,
}

// Shape says how an answer is put together from what a handler returns. It is read once, when the app opens.
@(private)
Shape :: struct {
	headers: []Header_Field,
	body:    ^runtime.Type_Info, // nil when there is none
	at:      uintptr, // where it is in what the handler returns
	is_rest: bool, // it is all of that but the headers
}

@(private)
Header_Field :: struct {
	name:        string, // in small letters
	field:       int, // of what the handler returns
	is_anywhere: bool, // it is a location that may be on another site
}

// The headers of a request that no handler reads. Authorization is one of them in an app with tokens.
@(private = "file")
NOT_READ := [?]string{
	"authorization", "connection", "content-encoding", "content-length", "content-type", "cookie", "expect", "host", "keep-alive",
	"proxy-connection", "te", "trailer", "transfer-encoding", "upgrade",
}

// The headers of an answer that no contract has, because the framework writes them itself.
@(private = "file")
NOT_WRITTEN := [?]string{
	"accept-ranges", "allow", "connection", "content-encoding", "content-length", "content-range", "content-type", "date",
	"keep-alive", "retry-after", "set-cookie", "trailer", "transfer-encoding", "upgrade", "vary", "www-authenticate", "x-request-id",
}

// ---- of a request

// read_headers puts the headers of a request into the fields of the input that come from there. A text that comes twice is
// one text with both, as RFC 9110 says (5.3). One that the contract does not name is no mistake: every browser sends some.
@(private)
read_headers :: proc(reader: ^Reader, r: ^Route, fields: ^runtime.Type_Info_Struct, input: rawptr, given: []bool, sent: Request_Headers) -> bool {
	for field, i in r.fields {
		if field.place == "headers" {
			given[i] = true
			read_all_headers(reader, (^[]Header)(uintptr(input) + fields.offsets[i]), sent) or_return
			continue
		}
		if field.place != "header" {
			continue
		}
		text, count := header_of(sent, field.name)
		if count == 0 {
			continue
		}
		type, out := fields.types[i], rawptr(uintptr(input) + fields.offsets[i])
		append(&reader.path, field.name)
		if count > 1 && !is_text(plain_type(type)) {
			return wrong(reader, "given twice")
		}
		given[i] = true
		if plain_type(type).id == Time {
			at, is_date := read_http_date(text)
			if !is_date {
				return wrong(reader, "not a time such as Sat, 26 Dec 2026 16:23:41 GMT")
			}
			(^Time)(out)^ = at
			if is_maybe(type) {
				reflect.set_union_variant_raw_tag({out, type.id}, 1)
			}
		} else {
			read_url_text(reader, text, type, out) or_return
		}
		pop(&reader.path)
	}
	return true
}

// These carry a login, or half of one, and a handler has no business with it. It finds who is calling in caps.caller.
@(private = "file")
OF_LOGINS := [?]string{"authorization", "cookie", "proxy-authorization"}

// read_all_headers reads every other header of a request, in the order of their names. One that came twice is there twice, in the
// order in which it came.
@(private = "file")
read_all_headers :: proc(reader: ^Reader, list: ^[]Header, sent: Request_Headers) -> bool {
	headers := make([dynamic]Header)
	switch s in sent {
	case ^http.Headers:
		names := make([dynamic]string, 0, http.headers_len(s^))
		for i := 0; true; {
			name, _ := http.headers_iter(s, &i) or_break
			append(&names, strings.to_lower(name))
		}
		slice.sort(names[:])
		for name, i in names {
			if i > 0 && names[i - 1] == name {
				continue
			}
			values := http.headers_get_all_iterator(s, name)
			for value in http.headers_get_all_iter(&values) {
				append(&headers, Header{name, value})
			}
		}
	case [][2]string:
		for pair in s {
			append(&headers, Header{strings.to_lower(pair[0]), pair[1]})
		}
		slice.stable_sort_by(headers[:], proc(a, b: Header) -> bool {return a.name < b.name})
	}
	kept := 0
	for header in headers {
		if slice.contains(OF_LOGINS[:], header.name) {
			continue
		}
		if !utf8.valid_string(header.value) {
			append(&reader.path, header.name)
			return wrong(reader, "not a text that can be stored")
		}
		headers[kept] = header
		kept += 1
	}
	list^ = headers[:kept]
	return true
}

@(private)
header_of :: proc(sent: Request_Headers, name: string) -> (text: string, count: int) {
	add :: proc(text: ^string, count: ^int, value: string) {
		text^ = value if count^ == 0 else strings.concatenate({text^, ", ", value})
		count^ += 1
	}
	switch s in sent {
	case ^http.Headers:
		values := http.headers_get_all_iterator(s, name)
		for value in http.headers_get_all_iter(&values) {
			add(&text, &count, value)
		}
	case [][2]string:
		for pair in s {
			if strings.equal_fold(pair[0], name) {
				add(&text, &count, pair[1])
			}
		}
	}
	return
}

// keep_headers copies those that the messages of a WebSocket need.
@(private)
keep_headers :: proc(r: ^Route, headers: ^http.Headers) -> [][2]string {
	kept := make([dynamic][2]string)
	for field in r.fields {
		if field.place == "header" {
			values := http.headers_get_all_iterator(headers, field.name)
			for value in http.headers_get_all_iter(&values) {
				append(&kept, [2]string{field.name, strings.clone(value)})
			}
		}
	}
	return kept[:]
}

// ---- of an answer

// answer_headers takes the headers out of what the handler has returned. One that cannot stand in a header fails the turn, so
// a client can never put a header of its own into an answer.
@(private)
answer_headers :: proc(t: ^Turn, data: rawptr) -> (fits: bool) {
	fields := runtime.type_info_base(type_info_of(t.route.data)).variant.(^runtime.Type_Info_Struct)
	headers := make([dynamic][2]string, 0, len(t.route.shape.headers))
	for header in t.route.shape.headers {
		at, type := rawptr(uintptr(data) + fields.offsets[header.field]), fields.types[header.field]
		if is_maybe(type) && !has_value(at, type) {
			continue
		}
		text, is_written := header_text({at, plain_type(type).id})
		if problem := wrong_header(t.route, header, text) if is_written else "and HTTP has no way to write what it was"; problem != "" {
			fail(t, fmt.aprintf("the header %s of its answer is %q, %s", header.name, text, problem))
			return false
		}
		append(&headers, [2]string{header.name, text})
	}
	t.out.headers = headers[:]
	return true
}

// header_text is a copy, because the memory of the sandbox is for the next turn by the time the answer goes out.
@(private = "file")
header_text :: proc(value: any) -> (text: string, ok: bool) {
	if value.id == Time {
		return http_date((^Time)(value.data)^)
	}
	if _, is_enum := runtime.type_info_base(type_info_of(value.id)).variant.(^runtime.Type_Info_Enum); is_enum {
		return reflect.enum_name_from_value_any(value)
	}
	text = as_text(value) or_return
	return strings.clone(text), true
}

@(private = "file")
wrong_header :: proc(r: ^Route, header: Header_Field, text: string) -> (problem: string) {
	if !fits_in_header(text) {
		return "and a header is one line of ASCII without a space around it"
	}
	switch header.name {
	case "location":
		// A browser takes "//" and "\" for the beginning of another site.
		switch {
		case strings.contains_any(text, ` \`) || text == "":
			return "and that is no address"
		case !header.is_anywhere && (text[0] != '/' || strings.has_prefix(text, "//")):
			return "and that is no path of this app. When it may be another site, the contract says so: `@header location: url`"
		}
	case "etag":
		quoted := strings.trim_prefix(text, "W/")
		if len(quoted) < 2 || quoted[0] != '"' || strings.index_byte(quoted[1:], '"') != len(quoted) - 2 || strings.index_byte(quoted, ' ') >= 0 {
			return "and an ETag is a text in quotes, as in `\"v5\"`"
		}
	case "cache-control":
		if r.caller != nil && !stays_with_caller(text) {
			return "and who is logged in gets an answer of their own, so it says private or no-store"
		}
	}
	return ""
}

@(private)
fits_in_header :: proc(text: string) -> bool {
	for c in transmute([]byte)text {
		if c < ' ' || c > '~' {
			return false
		}
	}
	return strings.trim_space(text) == text
}

// stays_with_caller tells whether a cache that many people share keeps its hands off an answer.
@(private = "file")
stays_with_caller :: proc(caching: string) -> bool {
	rest := caching
	for part in strings.split_iterator(&rest, ",") {
		if word := strings.trim_space(part); strings.equal_fold(word, "private") || strings.equal_fold(word, "no-store") {
			return true
		}
	}
	return false
}

// write_rest writes the body of an answer whose fields are all in there but the headers.
@(private)
write_rest :: proc(b: ^strings.Builder, data: rawptr, type: ^runtime.Type_Info) -> bool {
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	before := byte('{')
	for i in 0 ..< int(fields.field_count) {
		at := rawptr(uintptr(data) + fields.offsets[i])
		if place_of(fields, i) != "header" && !(is_maybe(fields.types[i]) && !has_value(at, fields.types[i])) {
			write_name(b, before, json_name(fields, i))
			write_json(b, at, fields.types[i]) or_return
			before = ','
		}
	}
	put(b, "{}" if before == '{' else "}")
	return true
}

// succeeded says whether a turn has ended the way that its operation wants. To send somebody on is a success too.
@(private)
succeeded :: proc(t: ^Turn) -> bool {
	return t.failure == nil && t.out.fault == "" && t.out.status < 400
}

// set_answer_headers is for a turn that has succeeded. When the client has this answer already, it hears only that.
@(private)
set_answer_headers :: proc(ctx: ^http.Ctx, t: ^Turn) {
	r := t.route
	for headers in ([][][2]string{r.says, t.out.headers}) {
		for header in headers {
			http.set_header(ctx, header[0], header[1])
		}
	}
	if t.out.is_secret {
		http.set_header(ctx, .Cache_Control, "no-store") // whatever the contract says: a new cookie goes out with this answer
	}
	if r.content != "" || t.out.is_file {
		http.set_header(ctx, "X-Content-Type-Options", "nosniff")
		if !is_no_page(t.out.content) {
			// Opened by itself it would run in the name of the app. This one is on top of what the contract may say.
			http.headers_add(&ctx.res.headers, "Content-Security-Policy", "sandbox")
		}
	}
	is_kept := http.headers_has(ctx.res.headers, .ETag) || http.headers_has(ctx.res.headers, .Last_Modified)
	if r.method != "GET" || t.out.status != 200 || !is_kept {
		return
	}
	if !http.headers_has(ctx.res.headers, .Cache_Control) {
		http.set_header(ctx, .Cache_Control, "no-cache") // it is there to be asked for again
	}
	ctx.res.status = .OK
	if !t.out.is_secret && http.is_not_modified(ctx) {
		if !t.out.is_file {
			body, content := what_goes_out(t.out)
			coding_for(ctx, content, len(body)) // so that it says the same as the answer that the client has
		}
		t.out = {status = 304}
	}
}

// ---- of a contract

// place_of is where the tag of a field says that it comes from or goes to.
@(private)
place_of :: proc(fields: ^runtime.Type_Info_Struct, i: int) -> string {
	return reflect.struct_tag_get(reflect.Struct_Tag(fields.tags[i]), "from")
}

// note_answer works out the shape of an answer, and its status.
@(private)
note_answer :: proc(r: ^Route) -> (problem: string) {
	r.shape = {}
	if r.data != nil {
		r.shape.body = type_info_of(r.data)
		if fields, is_struct := runtime.type_info_base(r.shape.body).variant.(^runtime.Type_Info_Struct); is_struct {
			if problem = take_apart(&r.shape, fields); problem != "" {
				return
			}
		}
	}
	names := make([dynamic]string, 0, len(r.says) + len(r.shape.headers), context.temp_allocator)
	for said in r.says {
		if said[1] == "" || !fits_in_header(said[1]) {
			return fmt.aprintf("%q cannot stand in the header %s", said[1], said[0])
		}
		append(&names, said[0])
	}
	for header in r.shape.headers {
		append(&names, header.name)
	}
	for name, i in names {
		switch {
		case !http.headers_valid_key(name) || strings.to_lower(name, context.temp_allocator) != name:
			return fmt.aprintf("%q is no name of a header in small letters", name)
		case slice.contains(NOT_WRITTEN[:], name) || strings.has_prefix(name, "access-control-"):
			return fmt.aprintf("the framework writes the header %s itself", name)
		case slice.contains(names[:i], name):
			return fmt.aprintf("its answer has the header %s twice", name)
		}
	}
	has_own := r.status != 0 || len(names) > 0 || r.content != ""
	if r.status == 0 {
		r.status = 200 if r.shape.body != nil else 204
	}
	is_redirect := r.status == 301 || r.status == 302 || r.status == 303 || r.status == 307 || r.status == 308
	body := Body.Json if r.shape.body == nil else body_kind(r.shape.body)
	switch {
	case !has_own:
	case r.is_step || r.messages || r.hears != nil || r.gives != .None:
		return "its answer has no status and no headers of its own, because it is for a step, for a WebSocket or a token"
	case !is_redirect && (r.status < 200 || r.status > 299 || r.status == 206):
		return fmt.aprintf("an answer does not succeed with a %d", r.status)
	case is_redirect && !slice.contains(names[:], "location"):
		return fmt.aprintf("a %d needs the header location", r.status)
	case r.shape.body != nil && (is_redirect || r.status == 204 || r.status == 205):
		return fmt.aprintf("an answer with a %d has no body", r.status)
	case body == .File && (r.content != "" || slice.contains(names[:], "content-disposition")):
		return "a runik.File says itself of what type it is, and what it is called"
	case r.content != "" && (r.file != "" || r.shape.body == nil || body == .Json && !(r.stream == .Out && r.pieces == .Texts) || body == .Text && !is_text(r.shape.body)):
		return fmt.aprintf("only a text or bytes can be %s", r.content)
	case strings.has_prefix(r.content, "text/html") || strings.has_prefix(r.content, "application/xhtml+xml"):
		return "HTML comes out of a page, where every value is escaped"
	}
	for said in r.says {
		if said[0] == "cache-control" && r.caller != nil && !stays_with_caller(said[1]) {
			return "who is logged in gets an answer of their own, so its cache-control says private or no-store"
		}
	}
	return ""
}

// take_apart finds the headers and the body among the fields of an answer.
@(private = "file")
take_apart :: proc(shape: ^Shape, fields: ^runtime.Type_Info_Struct) -> (problem: string) {
	headers := make([dynamic]Header_Field)
	whole, others := -1, 0
	for i in 0 ..< int(fields.field_count) {
		switch place_of(fields, i) {
		case "header":
			type := plain_type(fields.types[i])
			if !is_one_value(type) {
				return fmt.aprintf("%s: a header is one number, text, bool, enum or time", fields.names[i])
			}
			append(&headers, Header_Field{
				name        = json_name(fields, i),
				field       = i,
				is_anywhere = reflect.struct_tag_get(reflect.Struct_Tag(fields.tags[i]), "to") == "anywhere",
			})
		case "body":
			if whole >= 0 {
				return fmt.aprintf("%s: an answer has one body", fields.names[i])
			}
			whole = i
		case:
			others += 1
		}
	}
	shape.headers = headers[:]
	switch {
	case whole >= 0 && others > 0:
		return fmt.aprintf("%s is the body, and other fields are neither in it nor headers", fields.names[whole])
	case whole >= 0:
		shape.body, shape.at = fields.types[whole], fields.offsets[whole]
	case len(headers) > 0 && others > 0:
		shape.is_rest = true
	case len(headers) > 0:
		shape.body = nil
	}
	return ""
}

// is_one_value tells what can stand in a header.
@(private)
is_one_value :: proc(type: ^runtime.Type_Info) -> bool {
	#partial switch _ in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_Enum:
		return true
	}
	return false
}

// wrong_input_header says why a field of an input cannot come in the header that is called like it.
@(private)
wrong_input_header :: proc(app: ^App, r: ^Route, name: string, type: ^runtime.Type_Info) -> (problem: string) {
	switch {
	case !http.headers_valid_key(name) || strings.to_lower(name, context.temp_allocator) != name:
		return "a header is called by its name in small letters"
	case slice.contains(NOT_READ[:], name) && (name != "authorization" || app.token.type != nil) || strings.has_prefix(name, "sec-websocket-"):
		return "this header is for the framework, and not for an app"
	case !is_one_value(plain_type(type)):
		return "a header is one number, text, bool, enum or time"
	case r.is_look_up:
		return "who is calling is in the token, and in no header"
	}
	return ""
}

// note_varies writes down which headers the answer to a GET depends on. The names are those of the contract, so nothing that a
// client sends gets into its answer. For an operation that gets all headers it is any of them.
@(private)
note_varies :: proc(r: ^Route) {
	if r.method != "GET" {
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	for field in r.fields {
		switch field.place {
		case "header":
			append(&names, field.name)
		case "headers":
			r.varies = strings.clone("*")
			return
		}
	}
	r.varies = strings.join(names[:], ", ")
}

// note_names puts together what the pages of other sites may send and read, see cookie.odin.
@(private)
note_names :: proc(app: ^App) {
	add :: proc(b: ^strings.Builder, name: string) {
		rest := strings.to_string(b^)
		for known in strings.split_iterator(&rest, ", ") {
			if strings.equal_fold(known, name) {
				return
			}
		}
		strings.write_string(b, ", ")
		strings.write_string(b, name)
	}
	asks, says := strings.builder_make(), strings.builder_make()
	strings.write_string(&asks, "Authorization, Content-Type")
	strings.write_string(&says, "Retry-After, X-Request-Id")
	for &r in app.routes {
		for field in r.fields {
			if field.place == "header" {
				add(&asks, field.name)
			}
		}
		if r.data == File {
			add(&says, "Content-Disposition")
		}
		for said in r.says {
			add(&says, said[0])
		}
		for header in r.shape.headers {
			add(&says, header.name)
		}
	}
	app.asks_headers, app.says_headers = strings.to_string(asks), strings.to_string(says)
}
