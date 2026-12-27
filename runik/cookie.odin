#+build !freestanding
package runik

import http "http"
import "core:slice"
import "core:strings"
import "core:time"

// A browser keeps the token of a caller in a cookie, and brings it along by itself. So an app with cookies also looks at
// which page made the browser send a request.
//
//	Set-Cookie: __Host-session=v4.local...; Max-Age=2592000; Path=/; SameSite=Lax; Secure; HttpOnly
//
// With `__Host-` a browser takes it only over HTTPS and only from this host, so no neighbour below the same domain can
// slip one in. `HttpOnly` hides it from the scripts of a page, and `SameSite=Lax` keeps it out of most requests that a
// page of another site makes. For the others there is is_from_elsewhere.

@(private)
cookie_name :: proc(app: ^App) -> string {
	return "session" if app.plain_cookie else "__Host-session"
}

// set_cookie gives the browser of a client this token, for as long as it is good. An empty one takes away what is there.
@(private = "file")
set_cookie :: proc(app: ^App, ctx: ^http.Ctx, token: string, life: Time) {
	_ = http.set_cookie(ctx, {
		name         = cookie_name(app),
		value        = token,
		path         = "/",
		max_age_secs = int(life / SECOND) if token != "" else 0,
		same_site    = .Lax,
		secure       = !app.plain_cookie,
		http_only    = true,
	})
	http.set_header(ctx, .Cache_Control, "no-store")
}

// finish_login says in the answer of a turn what became of the login of its caller. What the handler gave counts more
// than what the step found that looked the login up. That one counts also when the handler has failed.
@(private)
finish_login :: proc(ctx: ^http.Ctx, t: ^Turn) {
	context.allocator = context.temp_allocator
	app := t.app
	if login_is_over(t) {
		if t.by == .Cookie {
			set_cookie(app, ctx, "", 0)
		}
		if is_sent_to_login(ctx, t.route, t.by) {
			t.out = {status = 303}
		}
		return
	}
	token, has_one := t.out.cookie.?
	life := app.token.life
	if !has_one && t.renewed != nil && t.by == .Cookie {
		claims, _ := write_claims(&app.token, {caller = t.renewed, made = t.now, ends = t.ends}) // conclude has looked whether that fits
		token, life, has_one = seal_token(app, claims), t.ends - t.now, true
	}
	if has_one {
		t.out.is_secret = true
		set_cookie(app, ctx, token, life)
	}
}

// login_is_over says whether a turn has ended because the step that looks up a login has failed.
@(private)
login_is_over :: proc(t: ^Turn) -> bool {
	return t.failure != nil && t.order[t.place].keeps == AS_CALLER
}

// is_sent_to_login is for the answer to a request where nobody knows who sends it. A browser that asked for a page gets
// the one for the login instead, and everybody else a 401.
@(private)
is_sent_to_login :: proc(ctx: ^http.Ctx, r: ^Route, by: Carrier) -> bool {
	if r.page != nil && r.login != "" && by != .Bearer {
		http.set_header(ctx, .Location, r.login)
		return true
	}
	if .Bearer in r.takes {
		http.set_header(ctx, .WWW_Authenticate, "Bearer")
	}
	return false
}

// closed_login finds an operation that sends browsers to a page for the login which is not there, or which needs a login
// itself. A browser would go round and round.
@(private)
closed_login :: proc(app: ^App) -> (problem: string) {
	for &r in app.routes {
		if r.login == "" || app.web[r.login] != nil {
			continue
		}
		if page, _ := match(app.routes[:], "GET", r.login); page == nil {
			complain(app, r.loc, "%s: who has no login is sent to %s, and that is no file of web and no GET", r.pattern, r.login)
		} else if page.caller != nil {
			complain(app, r.loc, "%s: who has no login is sent to %s, and that needs one itself", r.pattern, r.login)
		}
	}
	return app.problem
}

// ---- other sites

// is_from_elsewhere tells whether a page of another site made a browser send this request. Every browser of the last
// years says that itself. An older one says from which site the page is, and that has to be the one that was asked. When
// there is neither, no browser sends it. Go's net/http does the same.
@(private)
is_from_elsewhere :: proc(ctx: ^http.Ctx) -> bool {
	if site := http.headers_get(ctx.req.headers, "Sec-Fetch-Site"); site != "" {
		return site != "same-origin" && site != "none"
	}
	origin := http.headers_get(ctx.req.headers, .Origin)
	if origin == "" {
		return false
	}
	_, _, host := strings.partition(origin, "://")
	return host == "" || !strings.equal_fold(host, http.headers_get(ctx.req.headers, .Host))
}

// is_welcome tells whether a page of a site that --origin names sends this request. Its browser shows the page the
// answer only when that says so.
@(private)
is_welcome :: proc(app: ^App, ctx: ^http.Ctx) -> bool {
	if len(app.origins) == 0 {
		return false
	}
	http.headers_add(&ctx.res.headers, .Vary, "Origin") // for whoever keeps the answer, also when it is none of them
	origin := http.headers_get(ctx.req.headers, .Origin)
	if !slice.contains(app.origins, origin) {
		return false
	}
	http.set_header(ctx, .Access_Control_Allow_Origin, origin)
	http.set_header(ctx, .Access_Control_Expose_Headers, app.says_headers)
	if app.has_cookies {
		http.set_header(ctx, .Access_Control_Allow_Credentials, "true")
	}
	return true
}

// answer_ahead answers the OPTIONS that a browser sends by itself before some requests of a page of another site: may
// the page send this? `allow` are the methods of the path.
@(private)
answer_ahead :: proc(app: ^App, ctx: ^http.Ctx, allow: string, now: Time, since: time.Tick) -> bool {
	allow := allow
	if ctx.req.line.method != .Options || http.headers_get(ctx.req.headers, .Access_Control_Request_Method) == "" {
		return false
	}
	if allow == "" {
		if web_file(app, ctx) == nil {
			return false
		}
		allow = WHAT_A_FILE_CAN_DO
	}
	http.set_header(ctx, .Access_Control_Allow_Methods, allow)
	http.set_header(ctx, .Access_Control_Allow_Headers, app.asks_headers)
	http.set_header(ctx, .Access_Control_Max_Age, "600")
	id := next_request()
	respond(ctx, {status = 204}, id)
	if !app.quiet {
		request_line(now, id, "OPTIONS", nil, 204, since, 0)
	}
	return true
}

// not_an_origin says why a text cannot be what a browser says in the header Origin. That one is compared as it is.
@(private)
not_an_origin :: proc(text: string) -> bool {
	scheme, _, host := strings.partition(text, "://")
	if scheme == "" || host == "" || strings.contains_any(host, "/?#@ *") || strings.has_suffix(host, ":") {
		return true
	}
	if scheme == "https" && strings.has_suffix(host, ":443") || scheme == "http" && strings.has_suffix(host, ":80") {
		return true
	}
	for c in transmute([]byte)text {
		if c <= ' ' || c >= 0x7f || c >= 'A' && c <= 'Z' {
			return true
		}
	}
	return false
}

// ---- headers of the app

// What the framework says itself. The headers of --origin are among them, also when nobody gives that option.
@(private = "file")
OUR_HEADERS := [?]string{
	"Accept-Ranges", "Access-Control-Allow-Credentials", "Access-Control-Allow-Headers", "Access-Control-Allow-Methods",
	"Access-Control-Allow-Origin", "Access-Control-Expose-Headers", "Access-Control-Max-Age", "Allow", "Cache-Control",
	"Connection", "Content-Encoding", "Content-Length", "Content-Range", "Content-Type", "Date", "ETag", "Last-Modified",
	"Location", "Retry-After", "Set-Cookie", "Transfer-Encoding", "Vary", "WWW-Authenticate", "X-Request-Id",
}

// read_header takes a line of --header apart, as in "Content-Security-Policy: default-src 'self'".
@(private)
read_header :: proc(line: string) -> (header: [2]string, problem: string) {
	name, _, value := strings.partition(line, ":")
	value = strings.trim_space(value)
	if value == "" || !http.headers_valid_key(name) {
		return {}, `a header looks like "Content-Security-Policy: default-src 'self'"`
	}
	for c in transmute([]byte)value {
		if c < ' ' || c == 0x7f {
			return {}, "a header is one line without control characters"
		}
	}
	for ours in OUR_HEADERS {
		if strings.equal_fold(name, ours) {
			return {}, "the framework writes that header itself"
		}
	}
	return {name, value}, ""
}

// add_headers puts the headers of --header into the answer with a page or a file of web.
@(private)
add_headers :: proc(app: ^App, ctx: ^http.Ctx) {
	for header in app.headers {
		http.set_header(ctx, header[0], header[1])
	}
}
