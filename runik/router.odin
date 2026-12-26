#+build !freestanding
package runik

import "base:intrinsics"
import "base:runtime"
import "core:hash"
import "core:strings"

// An app has a router of its own: ./generate writes it into router.gen.odin, for the routes of its contract and no
// others. It goes over the path of a request once, from left to right. On the way it finds out where a part ends, which
// of the fixed texts it is, and what a number in it is worth. Nothing looks for the question mark before, and nothing
// takes the path apart again behind it.
//
// This file has what such a router is made of, and how it gets into the app. An app without one, such as a contract that
// somebody wrote by hand, has `match` instead. Both give the same answers.

// Method is one that an operation can have. Any other one is Other.
Method :: enum u8 {
	Other,
	GET,
	POST,
	PUT,
	PATCH,
	DELETE,
}

// Found is what a router says about a request, besides the number of its operation.
Found :: struct {
	end:    int, // of the path in the target. Behind it is nothing, or the question mark
	allow:  string, // for when there is no operation: what the first path that fits can do, "" when none does
	values: [MOST_PARAMS]Value,
}

// A path has no more parameters than this.
MOST_PARAMS :: 16

// Value is the text of a parameter: where it is in the target, and what it is worth when it is plainly a number.
Value :: struct {
	from, to:  int,
	number:    i64,
	is_number: bool,
}

// Router gives the number of the operation for a request, or -1.
Router :: #type proc "contextless" (target: string, method: Method, found: ^Found) -> int

// Made_Router is a router and the routes that it was made for.
@(private)
Made_Router :: struct {
	find:   Router, // nil when nobody made one
	routes: u64, // a hash of their patterns, see is_made_for
	loc:    runtime.Source_Code_Location,
}

@(private)
the_router: Made_Router

// routed_by is what router.gen.odin calls before main, so that the file is all it takes.
routed_by :: proc "contextless" (router: Router, routes: u64, loc := #caller_location) {
	the_router = {router, routes, loc}
}

// is_made_for tells whether a router and a contract are about the same routes. The emitter counts the hash like this.
@(private)
is_made_for :: proc(router: Made_Router, routes: []Route) -> bool {
	sum := hash.fnv64a(nil)
	for r in routes {
		sum = hash.fnv64a(transmute([]byte)r.pattern, sum)
		sum = hash.fnv64a({'\n'}, sum)
	}
	return sum == router.routes
}

// find_route picks the operation for a request and says where in the target its parameters are.
@(private)
find_route :: proc(app: ^App, method, target: string, found: ^Found) -> (route: ^Route) {
	if app.router.find != nil {
		number := app.router.find(target, method_named(method), found)
		return &app.routes[number] if number >= 0 else nil
	}
	path, _, _ := strings.partition(target, "?")
	route, found.allow = match(app.routes[:], method, path)
	found.end = len(path)
	if route != nil && route.params != 0 {
		from, k := 0, 0
		for part in route.parts {
			value, _ := strings.split_iterator(&path, "/")
			if strings.has_prefix(part, ":") {
				found.values[k] = {from = from, to = from + len(value)}
				k += 1
			}
			from += len(value) + 1
		}
	}
	return
}

@(private)
method_named :: proc(method: string) -> Method {
	switch method {
	case "GET":    return .GET
	case "POST":   return .POST
	case "PUT":    return .PUT
	case "PATCH":  return .PATCH
	case "DELETE": return .DELETE
	}
	return .Other
}

// ---- what a router is made of

// ends tells whether the path ends here.
ends :: #force_inline proc "contextless" (target: string, at: int) -> bool {
	return at >= len(target) || target[at] == '?'
}

// goes_on tells whether another part begins here.
goes_on :: #force_inline proc "contextless" (target: string, at: int) -> bool {
	return at < len(target) && target[at] == '/'
}

// has_text tells whether this text comes next. It is known when the program is built, so this is a few comparisons of up
// to eight bytes at a time. The last two may overlap.
has_text :: #force_inline proc "contextless" (target: string, at: int, $text: string) -> bool {
	same :: #force_inline proc "contextless" ($T: typeid, p, q: [^]byte, at: int) -> bool {
		return intrinsics.unaligned_load((^T)(p[at:])) == intrinsics.unaligned_load((^T)(q[at:]))
	}
	if len(target) - at < len(text) {
		return false
	}
	p, q := raw_data(target)[at:], raw_data(string(text))
	when len(text) == 1 {
		return p[0] == q[0]
	} else when len(text) < 4 {
		return same(u16, p, q, 0) && same(u16, p, q, len(text) - 2)
	} else when len(text) < 8 {
		return same(u32, p, q, 0) && same(u32, p, q, len(text) - 4)
	} else {
		for i := 0; i < len(text) - 8; i += 8 {
			if !same(u64, p, q, i) {
				return false
			}
		}
		return same(u64, p, q, len(text) - 8)
	}
}

// text_part goes to the end of a part.
text_part :: #force_inline proc "contextless" (target: string, from: int, value: ^Value) -> (to: int) {
	to = from
	for to < len(target) && target[to] != '/' && target[to] != '?' {
		to += 1
	}
	value^ = {from = from, to = to}
	return
}

// number_part goes to the end of a part that should be a number, and reads it on the way. What is not plainly one, such
// as -0, 1e3, or one with more than 18 digits, is left to `bind`, which knows what it is or what is wrong with it.
number_part :: #force_inline proc "contextless" (target: string, from: int, value: ^Value) -> (to: int) {
	first := from + int(from < len(target) && target[from] == '-')
	number: i64
	to = first
	for to < len(target) && target[to] - '0' < 10 {
		number = number * 10 + i64(target[to] - '0')
		to += 1
	}
	digits := to - first
	is_plain := 0 < digits && digits <= 18 && (target[first] != '0' || to - from == 1)
	for to < len(target) && target[to] != '/' && target[to] != '?' {
		is_plain = false
		to += 1
	}
	value^ = {from, to, -number if first > from else number, is_plain}
	return
}

// other_methods is for a path that fits, and has no operation with this method. Another path may still have one.
other_methods :: #force_inline proc "contextless" (found: ^Found, allow: string) {
	if found.allow == "" {
		found.allow = allow
	}
}
