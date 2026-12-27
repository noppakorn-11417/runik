#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Guest :: struct {user: i64, name: string}
@(private = "file")
Outside :: struct {now: Time}
@(private = "file")
Inside :: struct {now: Time, caller: Guest}
@(private = "file")
Whom :: struct {user: i64}
@(private = "file")
Gone :: distinct Failure(401)
@(private = "file")
Gone_Error :: union {Gone}
@(private = "file")
Too_Late :: distinct Failure(409)
@(private = "file")
Late_Error :: union {Too_Late}

// guest_now is the step that looks a login up again. User 9 has logged out, and everybody else has another name by now.
@(private = "file")
guest_now :: proc(caps: ^Outside, input: Whom) -> (Guest, Gone_Error) {
	if input.user == 9 {
		return {}, Gone{"log in again"}
	}
	return {input.user, "now" if input.user != 8 else strings.repeat("long", 1000)}, nil
}
@(private = "file")
come_in :: proc(caps: ^Outside) -> Guest {
	return {7, "new"}
}
@(private = "file")
stay :: proc(caps: ^Inside) -> Guest {
	return {caps.caller.user, "stays"}
}
@(private = "file")
leave :: proc(caps: ^Inside) {}
@(private = "file")
who :: proc(caps: ^Inside) -> Guest {
	return caps.caller
}
@(private = "file")
too_late :: proc(caps: ^Inside) -> Late_Error {
	return Too_Late{"come tomorrow"}
}
@(private = "file")
breaks :: proc(caps: ^Inside) -> string {
	return "\xff"
}
@(private = "file")
long_text :: proc(caps: ^Inside) -> string {
	return strings.repeat("eggs and milk. ", 200)
}
@(private = "file")
open_to_all :: proc(caps: ^Outside) {}

@(private = "file")
contract_with_cookies :: proc(app: ^App) {
	@(static) files: [1]runtime.Load_Directory_File
	files = {{"guest.html", transmute([]byte)string("<p>{{name}}</p>")}}
	pages(app, files[:])
	token(app, Guest, "30d")
	step(app, "step guestNow", type_of(guest_now), guest_now, every = "5m")
	route(app, "POST /session", type_of(come_in), come_in, gives = .Cookie)
	route(app, "PUT /session", type_of(stay), stay, takes = {.Cookie}, gives = .Cookie, before = {"guestNow"})
	route(app, "DELETE /session", type_of(leave), leave, takes = {.Cookie}, gives = .No_Cookie)
	route(app, "GET /me", type_of(who), who, takes = {.Cookie})
	route(app, "GET /page", type_of(who), who, page = "pages/guest.html", takes = {.Cookie}, login = "/login")
	route(app, "GET /both", type_of(who), who, takes = {.Cookie, .Bearer})
	route(app, "GET /both/page", type_of(who), who, page = "pages/guest.html", takes = {.Cookie, .Bearer}, login = "/login.html")
	route(app, "GET /long", type_of(long_text), long_text, takes = {.Cookie})
	route(app, "POST /late", type_of(too_late), too_late, takes = {.Cookie})
	route(app, "POST /broken", type_of(breaks), breaks, takes = {.Cookie})
	route(app, "GET /login", type_of(come_in), come_in, page = "pages/guest.html")
	route(app, "POST /open", type_of(open_to_all), open_to_all)
	web(app, "web", {{"login.html", transmute([]byte)string("<p>log in</p>")}})
}

@(private = "file")
EMPTY :: "\r\nContent-Length: 0"

// with_cookie sends a request with a token in the cookie of the app, between two others.
@(private = "file")
with_cookie :: proc(w: ^With_Keys, line, token: string) -> string {
	return ask_on(w.server.endpoint.port, fmt.tprintf("%s\r\nCookie: theme=dark; %s=%s; last=1", line, cookie_name(&w.app), token))
}

@(private = "file")
status_of :: proc(answer: string) -> string {
	return answer[len("HTTP/1.1 "):][:3] if len(answer) > 12 else answer
}

@(private = "file")
body_of :: proc(answer: string) -> string {
	_, _, body := strings.partition(answer, "\r\n\r\n")
	return body
}

// token_of is what the cookie of an answer holds.
@(private = "file")
token_of :: proc(answer: string) -> string {
	_, _, rest := strings.partition(header(answer, "Set-Cookie"), "=")
	token, _, _ := strings.partition(rest, ";")
	return token
}

@(private = "file")
NO_COOKIE :: "__Host-session=; Max-Age=0; Path=/; SameSite=Lax; Secure; HttpOnly"
@(private = "file")
OLD :: -10 * time.Minute

@(private = "file")
token_for :: proc(w: ^With_Keys, user := 7, from: time.Duration = 0) -> string {
	return sealed_with(w.app.keys.list[0].key, fmt.tprintf(`{{"user":%d,"name":"then"`, user), from = from, kind = "runik.Guest")
}

@(test)
a_browser_gets_a_cookie_and_loses_it :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&w)
	port := w.server.endpoint.port

	given := ask_on(port, "POST /session" + EMPTY)
	token := token_of(given)
	testing.expect(t, status_of(given) == "204" && body_of(given) == "", given)
	testing.expect_value(t, header(given, "Set-Cookie"), fmt.tprintf("__Host-session=%s; Max-Age=2592000; Path=/; SameSite=Lax; Secure; HttpOnly", token))
	testing.expect_value(t, header(given, "Cache-Control"), "no-store")

	known := with_cookie(&w, "GET /me", token)
	testing.expect(t, status_of(known) == "200" && body_of(known) == `{"user":7,"name":"new"}`, known)
	testing.expect(t, header(known, "Set-Cookie") == "" && header(known, "Cache-Control") == "private, no-cache", known)
	// Any other way to bring it is none, also the one of an app without HTTPS.
	for line in ([]string{"GET /me", "GET /me\r\nCookie: session=%s", "GET /me\r\nCookie: x__Host-session=%s", "GET /me\r\nAuthorization: Bearer %s"}) {
		answer := ask_on(port, fmt.tprintf(line, token) if strings.contains(line, "%s") else line)
		testing.expectf(t, status_of(answer) == "401" && header(answer, "WWW-Authenticate") == "" && header(answer, "Set-Cookie") == "", "%s: %s", line, answer)
	}

	// Behind a proxy on the same machine every request has a Host like these, wherever the browser is.
	for host in ([]string{"127.0.0.1:8080", "localhost", "localhost:8080"}) {
		answer := exchange(port, fmt.tprintf("POST /session HTTP/1.1\r\nHost: %s\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", host))
		testing.expectf(t, strings.has_prefix(header(answer, "Set-Cookie"), "__Host-session=v4.local.") && strings.contains(header(answer, "Set-Cookie"), "; Secure"), "%s: %s", host, answer)
	}

	left := with_cookie(&w, "DELETE /session", token)
	testing.expect(t, status_of(left) == "204" && header(left, "Set-Cookie") == NO_COOKIE && header(left, "Cache-Control") == "no-store", left)
	// Without a login there is nothing to end.
	testing.expect_value(t, status_of(ask_on(port, "DELETE /session")), "401")

	@(static) plain: With_Keys
	plain.app.plain_cookie = true
	start_with_keys(t, &plain, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&plain)
	given = ask_on(plain.server.endpoint.port, "POST /session" + EMPTY)
	token = token_of(given)
	testing.expect_value(t, header(given, "Set-Cookie"), fmt.tprintf("session=%s; Max-Age=2592000; Path=/; SameSite=Lax; HttpOnly", token))
	testing.expect_value(t, status_of(with_cookie(&plain, "GET /me", token)), "200")
	testing.expect_value(t, status_of(ask_on(plain.server.endpoint.port, fmt.tprintf("GET /me\r\nCookie: __Host-session=%s", token))), "401")
}

// When a login was looked up, the browser gets a cookie that is fresh again and ends when the old one does, also when the
// handler fails after that. One that is gone goes away. What the handler gives counts more.
@(test)
an_old_cookie_is_made_new :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting // before stop_with_keys, which gives back what start_with_keys took
	context.allocator = context.temp_allocator
	LIFE :: 30 * 24 * 60 * MINUTE
	for c in ([]struct {
			line, status: string,
			ends:         Time, // from now, for the new cookie. 0 for none
		} {
			{"GET /me", "200", LIFE - 10 * MINUTE},
			{"GET /page", "200", LIFE - 10 * MINUTE},
			{"POST /late" + EMPTY, "409", LIFE - 10 * MINUTE},
			{"POST /broken" + EMPTY, "500", LIFE - 10 * MINUTE},
			{"PUT /session" + EMPTY, "204", LIFE},
			{"POST /open" + EMPTY, "204", 0},
			{"GET /login", "200", 0},
		}) {
		answer := with_cookie(&w, c.line, token_for(&w, from = OLD))
		testing.expectf(t, status_of(answer) == c.status && (header(answer, "Set-Cookie") != "") == (c.ends != 0), "%s: %s", c.line, answer)
		if c.ends == 0 {
			continue
		}
		now := time_now()
		claims, is_old, stranger := open_token(&w.app, token_of(answer), now)
		testing.expectf(t, stranger == .None && !is_old && abs(claims.ends - now - c.ends) < 5 * SECOND, "%s: %v, ends in %d", c.line, stranger, claims.ends - now)
		testing.expectf(t, header(answer, "Cache-Control") == "no-store", "%s: %s", c.line, answer)
		testing.expectf(t, stranger != .None || (^Guest)(claims.caller).name == ("stays" if c.ends == LIFE else "now"), "%s: %v", c.line, (^Guest)(claims.caller))
		life := fmt.tprintf("; Max-Age=%d; ", c.ends / SECOND)
		almost := fmt.tprintf("; Max-Age=%d; ", c.ends / SECOND - 1)
		testing.expectf(t, strings.contains(header(answer, "Set-Cookie"), life) || strings.contains(header(answer, "Set-Cookie"), almost), "%s: %s", c.line, answer)
	}
	testing.expect_value(t, header(with_cookie(&w, "DELETE /session", token_for(&w, from = OLD)), "Set-Cookie"), NO_COOKIE)

	// In the header the client keeps what it has, and that counts more than a cookie.
	old := token_for(&w, from = OLD)
	by_header := with_cookie(&w, fmt.tprintf("GET /both\r\nAuthorization: Bearer %s", old), token_for(&w, 9, from = OLD))
	testing.expect(t, status_of(by_header) == "200" && header(by_header, "Set-Cookie") == "", by_header)
	testing.expect(t, header(with_cookie(&w, "GET /both", old), "Set-Cookie") != "")

	gone := with_cookie(&w, "GET /me", token_for(&w, 9, from = OLD))
	testing.expect(t, status_of(gone) == "401" && body_of(gone) == `{"error":"gone","message":"log in again"}` && header(gone, "Set-Cookie") == NO_COOKIE, gone)
	page := with_cookie(&w, "GET /page", token_for(&w, 9, from = OLD))
	testing.expect(t, status_of(page) == "303" && header(page, "Location") == "/login" && header(page, "Set-Cookie") == NO_COOKIE, page)
	kept := ask_on(w.server.endpoint.port, fmt.tprintf("GET /both\r\nAuthorization: Bearer %s", token_for(&w, 9, from = OLD)))
	testing.expect(t, status_of(kept) == "401" && header(kept, "Set-Cookie") == "" && header(kept, "WWW-Authenticate") == "Bearer", kept)

	// The step gives more than fits into a cookie. That is a mistake of the app, and somebody has to hear of it.
	testing.expect_value(t, status_of(with_cookie(&w, "GET /me", token_for(&w, 8, from = OLD))), "500")
}

// A browser that asks for a page and has no login is sent to the page for it. Everybody else hears a 401.
@(test)
a_browser_without_a_login_is_sent_to_the_page_for_it :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&w)
	over := token_for(&w, from = -31 * 24 * time.Hour)
	for line in ([]string{"GET /page", "HEAD /page", fmt.tprintf("GET /page\r\nCookie: __Host-session=%s", over), "GET /both/page"}) {
		answer := ask_on(w.server.endpoint.port, line)
		where_to := "/login.html" if strings.contains(line, "both") else "/login"
		testing.expectf(t, status_of(answer) == "303" && header(answer, "Location") == where_to && body_of(answer) == "", "%s: %s", line, answer)
		testing.expect_value(t, status_of(ask_on(w.server.endpoint.port, fmt.tprintf("GET %s", header(answer, "Location")))), "200")
	}
	program := ask_on(w.server.endpoint.port, "GET /both/page\r\nAuthorization: Bearer eggs")
	testing.expect(t, status_of(program) == "401" && header(program, "Location") == "" && header(program, "WWW-Authenticate") == "Bearer", program)
}

// In an app with cookies nothing changes because a page of another site wants that, whether an operation needs a login or
// not. What sends no browser is not asked.
@(test)
a_page_of_another_site_changes_nothing :: proc(t: ^testing.T) {
	@(static) w, headers: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&w)
	start_with_keys(t, &headers, new_key(), contract = proc(app: ^App) {
		token(app, Guest, "30d")
		route(app, "GET /me", type_of(who), who, takes = {.Bearer})
		route(app, "POST /open", type_of(open_to_all), open_to_all)
	})
	defer stop_with_keys(&headers)
	OPEN, SITE, ORIGIN :: "POST /open" + EMPTY, "\r\nSec-Fetch-Site: ", "\r\nOrigin: "
	for c in ([][2]string { // ask_on has x as its Host
			{OPEN, "204"},
			{OPEN + SITE + "same-origin", "204"},
			{OPEN + SITE + "none", "204"},
			{OPEN + SITE + "same-site", "403"},
			{OPEN + SITE + "cross-site", "403"},
			{OPEN + SITE + "something-new", "403"},
			{OPEN + ORIGIN + "http://x", "204"},
			{OPEN + ORIGIN + "https://x", "204"},
			{OPEN + ORIGIN + "https://X", "204"},
			{OPEN + ORIGIN + "https://x.example", "403"},
			{OPEN + ORIGIN + "https://x:8443", "403"},
			{OPEN + ORIGIN + "null", "403"},
			// What the browser says of itself counts more: a proxy may have changed the Host.
			{OPEN + SITE + "same-origin" + ORIGIN + "https://www.example.com", "204"},
			{OPEN + SITE + "cross-site" + ORIGIN + "http://x", "403"},
			{"POST /session" + EMPTY + SITE + "cross-site", "403"},
			{"DELETE /session" + SITE + "cross-site", "403"},
			{"GET /login" + SITE + "cross-site", "200"},
			{"HEAD /login" + SITE + "cross-site", "200"},
			{"GET /login.html" + SITE + "cross-site", "200"},
			{"GET /me" + SITE + "cross-site", "401"},
			{"POST /nowhere" + EMPTY + SITE + "cross-site", "404"},
			{"POST /me" + EMPTY + SITE + "cross-site", "405"},
		}) {
		answer := ask_on(w.server.endpoint.port, c[0])
		testing.expectf(t, status_of(answer) == c[1], "%s: %s", c[0], answer)
		if c[1] == "403" {
			testing.expectf(t, body_of(answer) == `{"error":"cross_site","message":"a page of another site cannot do this"}` && header(answer, "Set-Cookie") == "", "%s: %s", c[0], answer)
		}
	}
	// It does not even have to send its body, or a login of somebody.
	big := exchange(w.server.endpoint.port, "POST /open HTTP/1.1\r\nHost: x\r\nSec-Fetch-Site: cross-site\r\nContent-Length: 10000000\r\n\r\n")
	testing.expect_value(t, status_of(big), "403")
	testing.expect_value(t, status_of(with_cookie(&w, "DELETE /session" + SITE + "cross-site", token_for(&w))), "403")
	// A header comes from no browser by itself, so an app that takes nothing else has nothing to fear.
	testing.expect_value(t, status_of(ask_on(headers.server.endpoint.port, OPEN + SITE + "cross-site")), "204")
}

// Pages of a site that --origin names may call the app, and see its answers. Nobody else is told more than before.
@(test)
a_site_that_is_named_may_call :: proc(t: ^testing.T) {
	@(static) w, simple: With_Keys
	FRIEND, OTHER :: "https://www.example.com", "https://www.example.org"
	origins := []string{"https://app.example.com:8443", FRIEND}
	w.app.origins, simple.app.origins = origins, origins
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&w)
	start_with_keys(t, &simple, new_key(), contract = proc(app: ^App) {
		route(app, "POST /open", type_of(open_to_all), open_to_all)
		web(app, "web", {{"index.html", transmute([]byte)string("<p>hello</p>")}})
	})
	defer stop_with_keys(&simple)
	from :: proc(line, origin: string) -> string {
		return fmt.tprintf("%s\r\nSec-Fetch-Site: cross-site\r\nOrigin: %s", line, origin)
	}
	port := w.server.endpoint.port
	for c in ([][3]string { // what a friend hears, and what anybody else does
			{"POST /session" + EMPTY, "204", "403"},
			{"GET /me", "401", "401"},
			{"GET /page", "303", "303"},
			{"POST /nowhere" + EMPTY, "404", "404"},
			{"GET /login.html", "200", "200"},
		}) {
		line := c[0]
		friend, other := ask_on(port, from(line, FRIEND)), ask_on(port, from(line, OTHER))
		testing.expectf(t, status_of(friend) == c[1], "%s: %s", line, friend)
		testing.expectf(t, header(friend, "Access-Control-Allow-Origin") == FRIEND && header(friend, "Access-Control-Allow-Credentials") == "true", "%s: %s", line, friend)
		testing.expectf(t, header(friend, "Access-Control-Expose-Headers") == "Retry-After, X-Request-Id", "%s: %s", line, friend)
		testing.expectf(t, !strings.contains(other, "Access-Control-"), "%s: %s", line, other)
		testing.expectf(t, status_of(other) == c[2], "%s: %s", line, other)
		for answer in ([]string{friend, other}) {
			testing.expectf(t, header(answer, "Vary") == "Origin", "whoever keeps it has to know: %s", answer)
		}
	}
	// A browser asks before it sends more than a form could.
	ahead :: proc(path, origin: string) -> string {
		return from(fmt.tprintf("OPTIONS %s\r\nAccess-Control-Request-Method: PUT\r\nAccess-Control-Request-Headers: content-type", path), origin)
	}
	yes := ask_on(port, ahead("/session", FRIEND))
	testing.expect(t, status_of(yes) == "204" && body_of(yes) == "", yes)
	testing.expect_value(t, header(yes, "Access-Control-Allow-Origin"), FRIEND)
	testing.expect_value(t, header(yes, "Access-Control-Allow-Credentials"), "true")
	testing.expect_value(t, header(yes, "Access-Control-Allow-Headers"), "Authorization, Content-Type")
	testing.expect_value(t, header(yes, "Access-Control-Max-Age"), "600")
	for method in ([]string{"DELETE", "POST", "PUT"}) {
		testing.expectf(t, strings.contains(header(yes, "Access-Control-Allow-Methods"), method), "%s", yes)
	}
	// Anybody else hears only what the address can do, and then their browser does not send the request.
	no := ask_on(port, ahead("/session", OTHER))
	testing.expect(t, status_of(no) == "200" && header(no, "Allow") == "POST, PUT, DELETE, OPTIONS" && !strings.contains(no, "Access-Control-"), no)
	testing.expect_value(t, status_of(ask_on(port, ahead("/nowhere", FRIEND))), "404")
	testing.expect_value(t, status_of(ask_on(port, ahead("/nowhere", OTHER))), "404")
	for each in ([][2]string{{"/login.html", "GET, HEAD, OPTIONS"}, {"/session", "POST, PUT, DELETE, OPTIONS"}}) {
		answer := ask_on(port, ahead(each[0], FRIEND))
		testing.expectf(t, status_of(answer) == "204" && header(answer, "Access-Control-Allow-Methods") == each[1], "%s: %s", each[0], answer)
	}
	// A friend asks the same without a request to follow.
	only := ask_on(port, from("OPTIONS /session", FRIEND))
	testing.expect(t, status_of(only) == "200" && header(only, "Allow") == "POST, PUT, DELETE, OPTIONS" && header(only, "Access-Control-Allow-Origin") == FRIEND, only)

	// An app without logins can have such friends too. There is no cookie to bring along.
	plain := ask_on(simple.server.endpoint.port, from("POST /open" + EMPTY, FRIEND))
	testing.expect(t, status_of(plain) == "204" && header(plain, "Access-Control-Allow-Origin") == FRIEND && header(plain, "Access-Control-Allow-Credentials") == "", plain)
	testing.expect_value(t, status_of(ask_on(simple.server.endpoint.port, from("POST /open" + EMPTY, OTHER))), "204")
	testing.expect_value(t, status_of(ask_on(simple.server.endpoint.port, ahead("/open", FRIEND))), "204")
	testing.expect_value(t, status_of(ask_on(simple.server.endpoint.port, "GET /")), "200")
}

// An answer that brings a cookie is sent as it is: how short it gets would tell something about what is in it.
@(test)
a_cookie_is_never_compressed :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.compress = true
	w.app.headers = {{"Content-Security-Policy", "default-src 'self'"}, {"X-Frame-Options", "DENY"}}
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies)
	defer stop_with_keys(&w)
	LONG :: "GET /long\r\nAccept-Encoding: gzip"
	fresh, old := with_cookie(&w, LONG, token_for(&w)), with_cookie(&w, LONG, token_for(&w, from = OLD))
	testing.expect(t, header(fresh, "Content-Encoding") == "gzip" && header(fresh, "Cache-Control") == "private, no-cache", fresh)
	testing.expect(t, header(old, "Content-Encoding") == "" && header(old, "Cache-Control") == "no-store" && len(body_of(old)) == 3000, old)
	// The headers of --header are for what a browser shows: pages and files.
	for line, i in ([]string{"GET /page", "GET /login.html", "GET /me"}) {
		answer := with_cookie(&w, line, token_for(&w))
		expected := [2]string{"default-src 'self'", "DENY"} if i < 2 else {}
		testing.expectf(t, status_of(answer) == "200" && [2]string{header(answer, "Content-Security-Policy"), header(answer, "X-Frame-Options")} == expected, "%s: %s", line, answer)
	}
}

// One of the app would take the place of the right one. So --header refuses whatever is in an answer without it.
@(test)
a_header_of_the_framework_is_not_for_the_app :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	w.app.compress, w.app.origins = true, {"https://a.example"}
	start_with_keys(t, &w, new_key(), contract = proc(app: ^App) {
		contract_with_cookies(app)
		once :: proc(caps: ^Outside, input: Whom) {}
		route(app, "GET /once/:user", type_of(once), once, at_most = {1, "1h", "user"})
	})
	defer stop_with_keys(&w)
	seen: strings.Builder
	defer strings.builder_destroy(&seen)
	for line in ([]string{
		"GET /page", "GET /long", "GET /login.html", "POST /session" + EMPTY, "DELETE /login.html", "GET /both", "GET /once/1", "GET /once/1",
		"POST /broken" + EMPTY, "OPTIONS /me\r\nAccess-Control-Request-Method: GET",
	}) {
		for token in ([]string{token_for(&w), "none"}) {
			answer := with_cookie(&w, fmt.tprintf("%s\r\nOrigin: https://a.example\r\nAccept-Encoding: gzip", line), token)
			head, _, _ := strings.partition(answer, "\r\n\r\n")
			_, _, lines := strings.partition(head, "\r\n")
			for one in strings.split_iterator(&lines, "\r\n") {
				name, _, _ := strings.partition(one, ":")
				_, problem := read_header(fmt.tprintf("%s: x", name))
				testing.expectf(t, problem == "the framework writes that header itself", "%s in the answer to %s", name, line)
				fmt.sbprintf(&seen, "%s ", name)
			}
		}
	}
	for name in ([]string{"Access-Control-Allow-Credentials", "Access-Control-Allow-Methods", "Allow", "Content-Encoding", "ETag", "Location", "Retry-After", "Set-Cookie", "Vary", "WWW-Authenticate", "X-Request-Id"}) {
		testing.expectf(t, strings.contains(strings.to_string(seen), name), "no answer has %s: %s", name, strings.to_string(seen))
	}
}

// A record has who has logged in, and never what goes into the cookie. It plays again.
@(test)
a_login_in_a_record :: proc(t: ^testing.T) {
	@(static) w: With_Keys
	start_with_keys(t, &w, new_key(), contract = contract_with_cookies, records = true)
	defer stop_with_keys(&w)
	lasting := context.allocator
	defer context.allocator = lasting
	context.allocator = context.temp_allocator
	given := ask_on(w.server.endpoint.port, "POST /session" + EMPTY)
	testing.expect(t, status_of(given) == "204" && body_of(given) == "", given)
	with_cookie(&w, "GET /page", token_of(given))
	with_cookie(&w, "DELETE /session", token_of(given))
	record, lines := lines_of_record(&w)
	for expected, i in ([][5]string {
			{"-", "POST /session", "{}", "204", `{"user":7,"name":"new"}`},
			{`{"user":7,"name":"new"}`, "GET /page", "{}", "200", `{"user":7,"name":"new"}`},
			{`{"user":7,"name":"new"}`, "DELETE /session", "{}", "204", "-"},
		}) {
		testing.expect_value(t, [5]string{lines[i][1], lines[i][2], lines[i][3], lines[i][4], lines[i][5]}, expected)
	}
	testing.expect(t, !strings.contains(record, "v4."), record)
	again: App
	testing.expect_value(t, open_to_try(&again, contract_with_cookies, nil), "")
	defer close(&again)
	testing.expect_value(t, replay(&again, "record", record), 0)
}

@(test)
what_goes_wrong_with_cookies_is_said :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([]struct {
			contract: proc(app: ^App),
			problem:  string,
		} {
			{proc(app: ^App) {route(app, "GET /me", type_of(who), who, takes = {.Cookie}, login = "/login.html")}, "GET /me: who has no login is sent to /login.html, and that is no file of web and no GET"},
			{proc(app: ^App) {route(app, "GET /me", type_of(who), who, takes = {.Cookie}, login = "/me")}, "GET /me: who has no login is sent to /me, and that needs one itself"},
			{proc(app: ^App) {route(app, "GET /me", type_of(who), who, takes = {.Bearer}, login = "/login.html")}, "GET /me: who has no login is sent to /login.html, and only an operation that takes a cookie does that"},
			{proc(app: ^App) {route(app, "GET /me", type_of(who), who, takes = {.No_Cookie})}, "GET /me: the token of a caller comes in the header or in a cookie, and in no other way"},
			{proc(app: ^App) {route(app, "POST /open", type_of(open_to_all), open_to_all, gives = .Cookie)}, "POST /open: it gives out a token, so it has to return what one holds"},
			{proc(app: ^App) {route(app, "GET /me", type_of(who), who, takes = {.Cookie}, gives = .No_Cookie)}, "GET /me: it takes the cookie of the caller away, so it returns nothing, and the app has tokens"},
		}) {
		app: App
		token(&app, Guest, "30d")
		problem := open(&app, c.contract)
		testing.expectf(t, strings.has_suffix(problem, c.problem), "expected %q, got %q", c.problem, problem)
	}

	serve_with :: proc(o: Options) -> string {
		o := o
		o.native = true
		return serve_command(contract_with_cookies, o)
	}
	testing.expect_value(t, serve_with({plain_cookie = true, address = "0.0.0.0"}), "--plain-cookie stays on 127.0.0.1, because whoever is on the way can take such a cookie: leave out --address, or answer over HTTPS without --plain-cookie")
	testing.expect_value(t, serve_command(proc(app: ^App) {}, {native = true, plain_cookie = true}), "this app has no logins, so it gives out no cookie: leave out --plain-cookie")
	list :: proc(text: string) -> [dynamic]string {
		one := make([dynamic]string)
		append(&one, text)
		return one
	}
	for origin in ([]string{"www.example.com", "https://", "https://www.example.com/", "https://www.example.com/app", "https://WWW.example.com", "https://www.example.com:443", "http://localhost:80", "https://a@b", "*", "https://*.example.com", "null", ""}) {
		testing.expectf(t, strings.contains(serve_with({origins = list(origin)}), "is not what a browser says"), "%q", origin)
	}
	for origin in ([]string{"https://www.example.com", "http://localhost:3000", "https://www.example.com:8443", "http://[::1]:8080", "capacitor://localhost"}) {
		testing.expectf(t, !not_an_origin(origin), "%q", origin)
	}
	for c in ([][2]string {
			{"X-Frame-Options", `a header looks like "Content-Security-Policy: default-src 'self'"`},
			{"X-Frame-Options:", `a header looks like "Content-Security-Policy: default-src 'self'"`},
			{"X Frame: DENY", `a header looks like "Content-Security-Policy: default-src 'self'"`},
			{"X-Frame-Options: DENY\r\nX-More: 1", "a header is one line without control characters"},
			{"cache-control: public", "the framework writes that header itself"},
		}) {
		testing.expect_value(t, serve_with({headers = list(c[0])}), fmt.tprintf("--header %q: %s", c[0], c[1]))
	}
	header, problem := read_header("Content-Security-Policy: default-src 'self'; img-src https://a.example:8443")
	testing.expect_value(t, problem, "")
	testing.expect_value(t, header, [2]string{"Content-Security-Policy", "default-src 'self'; img-src https://a.example:8443"})
}
