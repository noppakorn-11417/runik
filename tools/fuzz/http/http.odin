// Feeds bytes from libFuzzer to a whole connection of Runik's HTTP server, twice: at once, and in pieces.
// Both have to get the same answers.
package fuzz_http

import http "fuzz_root:runik/http"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"

@(private)
server: http.Server
@(private)
handlers: [2]http.Handler

@(export)
LLVMFuzzerInitialize :: proc "c" (argc: ^i32, argv: ^^cstring) -> i32 {
	context = runtime.default_context()
	#force_no_inline runtime._startup_runtime()
	handlers = {http.body_parser, http.handler(nil, answer)}
	server = http.server_make({request_limits = {max_size = 16 * mem.Kilobyte}, body_limits = {max_size = 64 * mem.Kilobyte}, handlers = handlers[:], memory = 64 * mem.Megabyte, thread_count = 1})
	http.fuzz_open(&server)
	return 0
}

answer :: proc(_: rawptr, ctx: ^http.Ctx) {
	body, ok := http.body_parser_collect(ctx)
	b := strings.builder_make(http.temp_allocator(ctx))
	fmt.sbprintf(&b, "%v %q %d headers, %v %q", ctx.req.line.method, ctx.req.line.target, http.headers_len(ctx.req.headers), ok, string(body))
	http.respond_plain(ctx, strings.to_string(b))
}

@(export)
LLVMFuzzerTestOneInput :: proc "c" (data: [^]u8, size: uint) -> i32 {
	context = runtime.default_context()
	if size < 2 {
		return 0
	}
	piece, input := max(1, int(data[0])), data[1:size]
	whole, parts: [dynamic]byte
	defer delete(whole)
	defer delete(parts)
	end := http.fuzz_one(input, len(input), &whole)
	if end != .Closed {
		fmt.eprintfln("%v after %q, which got %q", end, string(input), string(whole[:]))
		runtime.trap()
	}
	http.fuzz_one(input, piece, &parts)
	// A server may leave out "100 Continue" when the body is there already, so that is no difference.
	CONTINUE :: "HTTP/1.1 100 Continue\r\n\r\n"
	one, _ := strings.remove_all(string(whole[:]), CONTINUE, context.temp_allocator)
	other, _ := strings.remove_all(string(parts[:]), CONTINUE, context.temp_allocator)
	defer free_all(context.temp_allocator)
	if one != other {
		fmt.eprintfln("in pieces of %d: %q\nat once: %q\npieces:  %q", piece, string(input), string(whole[:]), string(parts[:]))
		runtime.trap()
	}
	return 0
}
