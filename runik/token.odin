#+build !freestanding
package runik

import "base:runtime"
import "core:crypto"
import "core:fmt"
import http "http"
import "core:nbio"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "live"
import "paseto"

// Who is calling stands in a token, a PASETO with the model of @token in it. The app has sealed it with a key of its
// own, so nobody else can read or make one. It comes with a request and is opened here, before the body is read. A
// handler only gets what was in it, as `caps.caller`: nothing of a token or a key goes into the sandbox, and none of
// this file is in the module.
//
//	v4.local.<sealed>.<footer>
//
//	sealed   {"login":1001,"user":1,"role":"member","iat":"2026-12-25T15:00:00Z","exp":"2027-01-24T15:00:00Z"}
//	footer   {"kid":"k4.lid..."}, which names the key. Everybody can read it
//
// The tag of a token also covers the name of the app and of the model, as in teams.Session, and that is not in it. So a
// token of another app, or of another kind, does not open, also when the key is the same.

@(private)
Token :: struct {
	type:    typeid, // what is in one. nil for an app that has none
	life:    Time,
	kind:    string, // "teams.Session"
	look_up: ^Route, // the step that says who that is by now, or nil
	every:   Time, // when a token is older than this
}

// Claims are what is in a token.
@(private)
Claims :: struct {
	caller: rawptr,
	made:   Time, // "iat"
	ends:   Time, // "exp"
	footer: string, // of its token, which names the key. It lasts as long as the app is open
}

// PASETO gives these names a meaning of its own.
@(private = "file")
TAKEN_NAMES := [?]string{"iss", "sub", "aud", "exp", "nbf", "iat", "jti"}

@(private)
add_token :: proc(app: ^App, caller: typeid, life: string, loc: runtime.Source_Code_Location) {
	type := type_info_of(caller)
	if app.token.type != nil {
		complain(app, loc, "an app has one kind of token, and that is %v already", app.token.type)
		return
	}
	named, is_named := type.variant.(^runtime.Type_Info_Named)
	fields, is_struct := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	if !is_named || !is_struct {
		complain(app, loc, "a token holds a struct that has a name, and %v is none", caller)
		return
	}
	for i in 0 ..< int(fields.field_count) {
		field := plain_type(fields.types[i])
		is_one_value := false
		#partial switch _ in runtime.type_info_base(field).variant {
		case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
			is_one_value = not_plain(field) == ""
		}
		if !is_one_value {
			complain(app, loc, "%v.%s: a field of a token is one number, text, bool, enum or time", caller, fields.names[i])
		}
		if slice.contains(TAKEN_NAMES[:], json_name(fields, i)) {
			complain(app, loc, "%v.%s: PASETO keeps the names %s for itself", caller, fields.names[i], strings.join(TAKEN_NAMES[:], ", ", context.temp_allocator))
		}
	}
	ok: bool
	app.token = {
		type = caller,
		kind = fmt.aprintf("%s.%s", named.pkg, named.name),
	}
	if app.token.life, ok = read_duration(life); !ok {
		complain(app, loc, "%q is not how long a token lives, which looks like 30d, 12h, 15m or 90s", life)
	}
}

// read_duration reads "30d": a whole number above 0 with at most five digits, and d, h, m or s.
@(private)
read_duration :: proc(text: string) -> (duration: Time, ok: bool) {
	if len(text) < 2 || len(text) > 6 {
		return
	}
	unit: Time
	switch text[len(text) - 1] {
	case 'd':
		unit = 24 * 60 * MINUTE
	case 'h':
		unit = 60 * MINUTE
	case 'm':
		unit = MINUTE
	case 's':
		unit = SECOND
	case:
		return
	}
	digits := text[:len(text) - 1]
	for c in digits {
		if c < '0' || c > '9' {
			return
		}
	}
	number, _ := strconv.parse_i64_of_base(digits, 10)
	return Time(number) * unit, number > 0
}

// write_claims writes what is sealed. The times are whole seconds, which is a shorter token.
@(private)
write_claims :: proc(token: ^Token, claims: Claims) -> (text: string, ok: bool) {
	inside := to_json({claims.caller, token.type}) or_return
	made := time_text(claims.made) or_return
	ends := time_text(claims.ends) or_return
	return fmt.aprintf(`%s%s"iat":"%sZ","exp":"%sZ"}}`, inside[:len(inside) - 1], "," if len(inside) > 2 else "", made[:19], ends[:19]), true
}

// read_claims reads what was sealed. This app wrote it, but maybe a version of it whose model was another one: `fits`
// says whether every field is there and has a value of its type, and `given` which ones do.
@(private)
read_claims :: proc(text: string, type: ^runtime.Type_Info) -> (claims: Claims, given: []bool, fits: bool) {
	fields := runtime.type_info_base(type).variant.(^runtime.Type_Info_Struct)
	claims.caller = new_value(type)
	given = make([]bool, fields.field_count)
	r: Reader
	start_reading(&r, text)
	next(&r, '{') or_return
	knows_all := true
	is_first := true
	for (more(&r, &is_first, '}') or_return) {
		name, _ := read_text(&r) or_return
		next(&r, ':') or_return
		at := r.at
		switch name {
		case "iat":
			read_value(&r, type_info_of(Time), &claims.made) or_return
		case "exp":
			read_value(&r, type_info_of(Time), &claims.ends) or_return
		case:
			i := field_named(fields, name)
			if i >= 0 && !given[i] && read_value(&r, fields.types[i], rawptr(uintptr(claims.caller) + fields.offsets[i])) {
				given[i] = true
				continue
			}
			knows_all = false
			r.at = at
			anything: Json
			read_value(&r, type_info_of(Json), &anything) or_return
		}
	}
	for is_given, i in given {
		knows_all &&= is_given || is_maybe(fields.types[i])
	}
	return claims, given, knows_all
}

// ---- keys

// Keys are those of the file that `serve --token-keys` names. The first one seals, and all of them open.
@(private)
Keys :: struct {
	list:   []Token_Key,
	before: ^Keys, // whose place these took. A thread may still look at those, so they stay until the app is closed
}

@(private)
Token_Key :: struct {
	key:    paseto.Local_Key,
	footer: string, // of every token that it seals
}

@(private)
new_key :: proc() -> (key: paseto.Local_Key) {
	crypto.rand_bytes(key.bytes[:])
	return
}

// read_keys reads one key from each line. A line that is empty or starts with # is for the reader, as in a story. What
// it says about a line never has the line in it.
@(private)
read_keys :: proc(path: string) -> (keys: ^Keys, problem: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil, fmt.aprintf("cannot read %s: %v", path, err)
	}
	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	list: [dynamic]Token_Key
	rest := string(data)
	for number := 1; rest != ""; number += 1 {
		line, _ := strings.split_lines_iterator(&rest)
		line = strings.trim_space(line)
		if line == "" || strings.has_prefix(line, "#") {
			continue
		}
		key: Token_Key
		is_key: bool
		{
			lasting := context.allocator
			context.allocator = context.temp_allocator // what the package makes on the way
			if key.key, is_key = paseto.read_key(line); is_key {
				key.footer = strings.clone(fmt.aprintf(`{{"kid":"%s"}}`, paseto.id_of(&key.key)), lasting)
			}
		}
		if !is_key {
			delete_keys(list[:])
			return nil, fmt.aprintf("%s:%d: a key looks like k4.local. and 43 characters behind it", path, number)
		}
		append(&list, key)
	}
	if len(list) == 0 {
		return nil, fmt.aprintf("%s has no key in it", path)
	}
	return new_clone(Keys{list = list[:]}), ""
}

@(private = "file")
delete_keys :: proc(list: []Token_Key) {
	for &key in list {
		crypto.zero_explicit(&key.key, size_of(key.key))
		delete(key.footer)
	}
	delete(list)
}

@(private)
close_keys :: proc(app: ^App) {
	for keys := app.keys; keys != nil; {
		before := keys.before
		delete_keys(keys.list)
		free(keys)
		keys = before
	}
	app.keys = nil
}

// Key_File is the file of the keys while the app serves.
@(private)
Key_File :: struct {
	app:   ^App,
	path:  string,
	seen:  Version, // at the last look
	timer: ^nbio.Operation, // of watch_keys
}

// Version is how a file looks from outside. One that is not there has none of it.
@(private)
Version :: struct {
	is_there: bool,
	written:  time.Time,
	size:     i64, // a file is empty before it is written, maybe in the same tick of the clock
	mode:     os.Permissions,
}

@(private)
open_keys :: proc(f: ^Key_File) -> (problem: string) {
	context.allocator = f.app.memory
	f.seen = version_of(f.path)
	f.app.keys, problem = read_keys(f.path)
	return
}

@(private = "file")
version_of :: proc(path: string) -> Version {
	info, err := os.stat(path, context.temp_allocator)
	return {true, info.modification_time, info.size, info.mode} if err == nil else {}
}

// watch_keys looks at the file once a second, on the event loop of this thread, and takes over new keys without a
// restart, as https does with a new certificate.
@(private)
watch_keys :: proc(f: ^Key_File) {
	f.timer = nbio.timeout_poly(time.Second, f, proc(_: ^nbio.Operation, f: ^Key_File) {
		watch_keys(f)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if line := look_at_keys(f); line != "" {
			fmt.eprintfln("runik: %s", line)
		}
	})
}

// look_at_keys takes over the keys of a file that looks different than before, and gives a line for the log. A file that is
// gone or that cannot be read changes nothing, and that is said once.
@(private)
look_at_keys :: proc(f: ^Key_File) -> (line: string) {
	now := version_of(f.path)
	if now == f.seen {
		return
	}
	f.seen = now
	context.allocator = f.app.memory
	keys, problem := read_keys(f.path)
	if problem != "" {
		defer delete(problem)
		return fmt.tprintf("the keys for tokens stay as they were: %s", problem)
	}
	keys.before = f.app.keys
	sync.atomic_store_explicit(&f.app.keys, keys, .Release)
	return fmt.tprintf("took over the keys for tokens in %s: %d open, and the first one seals", f.path, len(keys.list))
}

// stop_watching_keys comes on the thread of watch_keys, while its event loop is still there.
@(private)
stop_watching_keys :: proc(f: ^Key_File) {
	if f.timer != nil {
		nbio.remove(f.timer)
		f.timer = nil
	}
}

// ---- a request

// Stranger is why nobody knows who sends a request. The client hears the same for each of them, so that nobody learns
// what is wrong with a token. Only the log says it. The last one is a page of another site, which gets a 403.
@(private)
Stranger :: enum {
	None,
	No_Token,
	No_Paseto,
	Unknown_Key,
	Changed,
	Over,
	Old_Model,
	Elsewhere,
}

@(private = "file")
WHY := [Stranger]string {
	.None        = "",
	.No_Token    = "the request has no token",
	.No_Paseto   = "what the request has for a token does not look like one of this app",
	.Unknown_Key = "the token was sealed with a key that is not in the file of the keys",
	.Changed     = "the token was changed, or belongs to another app",
	.Over        = "the token is over",
	.Old_Model   = "the token does not hold what the contract says now",
	.Elsewhere   = "a page of another site made a browser send it, and no --origin names that site",
}

// seal_token makes the token that has this in it.
@(private)
seal_token :: proc(app: ^App, claims: string) -> string {
	key := &sync.atomic_load_explicit(&app.keys, .Acquire).list[0]
	return paseto.seal(&key.key, claims, key.footer, app.token.kind)
}

// token_size is how many characters the token has that this much goes into.
@(private)
token_size :: proc(claims: int) -> int {
	in_base64 :: proc(bytes: int) -> int {return (bytes * 4 + 2) / 3}
	FOOTER :: len(`{"kid":"k4.lid."}`) + 44
	return len(paseto.LOCAL) + in_base64(32 + claims + 32) + 1 + in_base64(FOOTER)
}

// open_token opens a token and says who that is. When it `is_old`, that may not be true any more, and a step has to look.
@(private)
open_token :: proc(app: ^App, token: string, now: Time) -> (claims: Claims, is_old: bool, stranger: Stranger) {
	if token == "" {
		return {}, false, .No_Token
	}
	footer, has_footer := paseto.footer_of(token)
	if !has_footer || !strings.has_prefix(token, paseto.LOCAL) {
		return {}, false, .No_Paseto
	}
	key: ^Token_Key
	for &k in sync.atomic_load_explicit(&app.keys, .Acquire).list {
		if k.footer == footer {
			key = &k
			break
		}
	}
	if key == nil {
		return {}, false, .Unknown_Key
	}
	text, _, is_ours := paseto.open(&key.key, token, app.token.kind)
	if !is_ours {
		return {}, false, .Changed
	}
	given: []bool
	fits: bool
	claims, given, fits = read_claims(text, type_info_of(app.token.type))
	if claims.ends <= now {
		return {}, false, .Over
	}
	look_up := app.token.look_up
	if !fits {
		// A version of the app with another model made it. The step can fill in the rest, when it finds what it needs.
		if look_up == nil {
			return {}, false, .Old_Model
		}
		fields := runtime.type_info_base(type_info_of(app.token.type)).variant.(^runtime.Type_Info_Struct)
		for needed in look_up.fields {
			if i := field_named(fields, needed.name); !given[i] && !is_maybe(fields.types[i]) {
				return {}, false, .Old_Model
			}
		}
	}
	is_old = look_up != nil && (!fits || is_stale(app, claims.made, now))
	claims.footer = key.footer
	return claims, is_old, .None
}

// is_stale says whether it is time to look up again what a token says that was made then. One that was made ahead of now comes
// from a server whose clock is wrong. That may be a minute, and no more. With @every("0s") none is fresh, whenever it was made.
@(private = "file")
is_stale :: proc(app: ^App, made, now: Time) -> bool {
	return app.token.every == 0 || now - made > app.token.every || made - now > MINUTE
}

// still_holds is for somebody who stays after their token was opened: whether it is good by now, and whether what it says
// has to be looked up again. The key can be gone from the file meanwhile.
@(private)
still_holds :: proc(app: ^App, who: ^Admitted, now: Time) -> (is_old, holds: bool) {
	if who.ends <= now {
		return
	}
	for &k in sync.atomic_load_explicit(&app.keys, .Acquire).list {
		if k.footer == who.footer {
			return who.is_old || app.token.look_up != nil && is_stale(app, who.made, now), true
		}
	}
	return
}

// token_in finds the token of a request, where the contract says that it comes.
@(private = "file")
token_in :: proc(app: ^App, r: ^Route, ctx: ^http.Ctx) -> (token: string, by: Carrier) {
	if .Bearer in r.takes {
		scheme, _, rest := strings.partition(http.headers_get(ctx.req.headers, .Authorization), " ")
		if strings.equal_fold(scheme, "Bearer") {
			return strings.trim_space(rest), .Bearer
		}
	}
	if .Cookie in r.takes {
		if value, is_there := http.get_cookie(ctx, cookie_name(app)); is_there {
			return value, .Cookie
		}
	}
	return "", .None
}

// Admitted is what admit knows of a request, for when its body is there.
@(private)
Admitted :: struct {
	route:  ^Route,
	caller: rawptr, // nil when everybody may call
	is_old: bool, // what the token says of them has to be looked up again
	by:     Carrier,
	made:   Time,
	ends:   Time,
	footer: string, // see Claims
}

// admit looks at a request before its body is read, so that nobody can make the app take one without a login. Only an
// app that has tokens, or that pages of other sites may call, puts it in front. In any other, `answer` sends those here
// who ask for a WebSocket.
@(private)
admit :: proc(data: rawptr, ctx: ^http.Ctx, next: []http.Handler) {
	context.allocator = context.temp_allocator
	app := (^Front)(data).app
	since, now := tick_now(), time_now()
	is_friend := is_welcome(app, ctx)
	method := method_of(ctx)
	found: Found = ---
	route := find_route(app, method, ctx.req.line.target, &found)
	if route == nil {
		if !is_friend || !answer_ahead(app, ctx, found.allow, now, since) {
			http.context_add(ctx, Admitted{})
			answer(data, ctx) // with a file, or 404 or 405. Nobody has to send a body for that
		}
		return
	}
	admitted := Admitted {
		route = route,
	}
	stranger: Stranger
	// A page can read what comes from a WebSocket at another site, which it cannot with a request. So there it counts for
	// a GET too, and in every app.
	wants_socket := (route.messages || route.hears != nil) && live.is_wanted(ctx)
	if (app.has_cookies && method != "GET" || wants_socket) && !is_friend && is_from_elsewhere(ctx) {
		stranger = .Elsewhere
	} else if route.caller != nil {
		token: string
		claims: Claims
		token, admitted.by = token_in(app, route, ctx)
		claims, admitted.is_old, stranger = open_token(app, token, now)
		admitted.caller, admitted.made, admitted.ends, admitted.footer = claims.caller, claims.made, claims.ends, claims.footer
	}
	if stranger != .None {
		out: Outcome
		if stranger == .Elsewhere {
			out = refuse(403, "cross_site", "a page of another site cannot do this")
		} else if is_sent_to_login(ctx, route, admitted.by) {
			out = {status = 303}
		} else {
			out = unauthenticated()
		}
		id := next_request()
		@(static) said: [Stranger]Last_Said
		why := WHY[stranger]
		if stranger == .Elsewhere && wants_socket {
			why = fmt.tprintf("%s. Its Origin is %q, and the Host %q: a proxy in front has to pass on the Host", why, http.headers_get(ctx.req.headers, .Origin), http.headers_get(ctx.req.headers, .Host))
		}
		say_once(&said[stranger], now, id, route, out.status, why)
		if !app.quiet {
			request_line(now, id, method, route, out.status, since, 0)
		}
		respond(ctx, out, id)
		return
	}
	if route.caller != nil {
		http.set_header(ctx, .Cache_Control, "private, no-cache")
	}
	http.context_add(ctx, admitted)
	http.handle(next, ctx)
}

@(private)
unauthenticated :: proc() -> Outcome {
	return refuse(401, "unauthenticated", "log in first")
}

@(private)
gives_token :: proc(r: ^Route) -> bool {
	return r.gives == .Bearer || r.gives == .Cookie
}

// claims_of writes what goes into a token of somebody that is made now. One that does not get into a token fails the
// turn.
@(private)
claims_of :: proc(t: ^Turn, caller: rawptr) -> (claims: string, fits: bool) {
	token := &t.app.token
	written: bool
	if claims, written = write_claims(token, {caller = caller, made = t.now, ends = t.now + token.life}); !written {
		fail(t, "the response holds " + UNWRITABLE)
		return
	}
	if size := token_size(len(claims)); size > paseto.LONGEST {
		fail(t, fmt.aprintf("its token gets %d characters long, and %d is the most: put less into %s", size, paseto.LONGEST, type_text(type_info_of(token.type))))
		return
	}
	return claims, true
}

// give_token is how an operation answers whose answer is a token. A store to try things in answers with what is in it:
// a story and a record show who somebody is now, and never a token.
@(private)
give_token :: proc(t: ^Turn, caller: rawptr) {
	app := t.app
	claims := claims_of(t, caller) or_else ""
	if claims == "" {
		return
	}
	if app.tries || app.keys == nil {
		t.out.response, _ = to_json({caller, app.token.type})
	}
	if t.route.gives == .Cookie {
		t.out.status, t.out.is_empty = 204, true // what a story has as the answer is in the cookie
		if app.keys != nil {
			t.out.cookie = seal_token(app, claims)
		}
	} else if app.keys != nil {
		t.out.page, t.out.content, t.out.is_secret = seal_token(app, claims), PLAIN_TEXT, true
	}
}
