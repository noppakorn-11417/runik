package live

import "base:runtime"
import "core:strings"

import http "../http"
import "../ws"

// Wish is what a request says about WebSockets.
Wish :: struct {
	kind:   enum u8 {
		None,          // nothing: it is a request like any other
		Open,          // it wants one, and all that belongs to that is there
		Wrong,         // it wants one, and `why` says what is wrong with that
		Other_Version, // of the protocol. The answer has to name version 13
		Not_Here,      // it came over HTTPS, where there are none yet
	},
	why:    string,
	accept: [28]u8, // proves to the client that its request was understood
}

// is_wanted tells whether a request asks for a WebSocket at all, right or wrong.
is_wanted :: proc(ctx: ^http.Ctx) -> bool {
	return http.headers_has_token(&ctx.req.headers, .Upgrade, "websocket") || http.headers_has(ctx.req.headers, .Sec_WebSocket_Key)
}

// wish_of reads what RFC 6455 wants to be in the request of a client (4.2.1).
wish_of :: proc(ctx: ^http.Ctx) -> (wish: Wish) {
	// The value of a header that has to be there once.
	only :: proc(ctx: ^http.Ctx, name: http.Common_Header) -> string {
		all := http.headers_get_all_iterator(&ctx.req.headers, name)
		value, _ := http.headers_get_all_iter(&all)
		_, again := http.headers_get_all_iter(&all)
		return "" if again else value
	}
	h := &ctx.req.headers
	if !is_wanted(ctx) {
		return
	}
	if http.is_https(ctx) {
		wish.kind = .Not_Here
		wish.why = "WebSockets are only there without HTTPS so far"
		return
	}
	wish.kind = .Wrong
	if !http.headers_has_token(h, .Upgrade, "websocket") || !http.headers_has_token(h, .Connection, "upgrade") {
		wish.why = "a WebSocket needs the headers Connection: Upgrade and Upgrade: websocket, which a proxy has to pass on"
		return
	}
	if ctx.req.line.method != .Get || ctx.req.line.version != {1, 1} {
		wish.why = "a WebSocket begins with a GET of HTTP/1.1"
		return
	}
	if only(ctx, .Sec_WebSocket_Version) != "13" {
		wish.kind = .Other_Version
		wish.why = "only version 13 of the WebSocket protocol is known here"
		return
	}
	if !ws.accept_key(only(ctx, .Sec_WebSocket_Key), &wish.accept) {
		wish.why = "a WebSocket needs one header Sec-WebSocket-Key with 16 bytes in base64"
		return
	}
	// What comes behind the request would be taken for frames.
	length, _, is_number := http.get_content_length_header(&ctx.req)
	if !is_number || length > 0 || http.headers_has(h^, .Transfer_Encoding) {
		wish.why = "the request for a WebSocket has no body"
		return
	}
	wish.kind = .Open
	return
}

// open gives a request the WebSocket that it wants. `data` is for the address, which hears from `on_end` when it is not
// needed any more. False when there is no room for another one: then the request has no answer yet.
open :: proc(ctx: ^http.Ctx, wish: Wish, address: ^Address, data: rawptr = nil) -> bool {
	assert(wish.kind == .Open)
	wish := wish
	accept, clone_err := strings.clone(string(wish.accept[:]), http.transaction_allocator(ctx))
	if clone_err != nil || worker.is_closing {
		return false
	}
	c := take_place(address, data)
	if c == nil {
		return false
	}
	if _, err := http.context_add(ctx, c); err != nil {
		give_up_place(c)
		return false
	}
	ctx.res.status = .Switching_Protocols
	http.set_header(ctx, .Connection, "Upgrade")
	http.set_header(ctx, .Upgrade, "websocket")
	http.set_header(ctx, .Sec_WebSocket_Accept, accept)
	http.send_heading(ctx, take_over)
	return true
}

@(private)
take_over :: proc(ctx: ^http.Ctx, err: http.Send_Error) {
	c := http.context_get(ctx, ^Connection)^
	if err != nil {
		end(c) // the server has the socket, and closes it
		return
	}
	socket, early, no_memory := http.connection_detach(ctx, runtime.heap_allocator())
	if no_memory != nil {
		end(c)
		return
	}
	defer delete(early, runtime.heap_allocator())
	c.socket = socket
	c.flags -= {.Opening}
	c.opened = now()
	c.heard = c.opened
	start_heartbeat(c.address.hub.period)

	// What came with the request is read before anything else.
	if len(early) > 0 {
		memory, lend_err := http.lend(ws.HEADROOM + len(early) + 256)
		if lend_err != nil {
			close(c)
			return
		}
		copy(memory, early)
		c.codec.buf, c.codec.cap = raw_data(memory), u32(len(memory))
		c.codec.tail = u32(len(early))
	}
	worker.current = c
	if c.address.on_open != nil {
		c.address.on_open(c)
	}
	read(c)
}
