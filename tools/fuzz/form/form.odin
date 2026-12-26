// Feeds bytes from libFuzzer to the reader of forms. The first line is the Content-Type, and what follows is the body.
package fuzz_form

import runik "fuzz_root:runik"
import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(export)
LLVMFuzzerInitialize :: proc "c" (argc: ^i32, argv: ^^cstring) -> i32 {
	context = runtime.default_context()
	#force_no_inline runtime._startup_runtime()
	return 0
}

@(export)
LLVMFuzzerTestOneInput :: proc "c" (data: [^]u8, size: uint) -> i32 {
	context = runtime.default_context()
	// The reader frees nothing, because its memory belongs to a request. Every value is a block of libc, so that
	// AddressSanitizer sees its bounds, and the list of them frees them.
	list: mem.Tracking_Allocator
	mem.tracking_allocator_init(&list, runtime.heap_allocator())
	defer {
		for block in list.allocation_map {
			free(block, runtime.heap_allocator())
		}
		mem.tracking_allocator_destroy(&list)
	}
	context.allocator = mem.tracking_allocator(&list)

	type, _, body := bytes.partition(data[:size], {'\n'})
	if string(type) == "application/x-www-form-urlencoded" {
		look_at_urlencoded(body)
	} else {
		look_at_multipart(string(type), body)
	}
	free_all(context.temp_allocator)
	return 0
}

look_at_multipart :: proc(type: string, body: []byte) {
	parts, problem := runik.read_multipart(body, type)
	if problem != "" {
		return
	}
	mark, _, _ := bytes.partition(body, {'\r', '\n'})
	if len(parts) == 0 {
		mark = bytes.trim_suffix(mark, {'-', '-'})
	}
	if count := bytes.count(body, mark); count != len(parts) + 1 {
		complain(body, "%d parts, and %q is there %d times", len(parts), mark, count)
	}
	from, behind := uintptr(raw_data(body)), uintptr(raw_data(body)) + uintptr(len(body))
	for part in parts {
		start := uintptr(raw_data(part.contents))
		if start < from || start + uintptr(len(part.contents)) > behind {
			complain(body, "the contents of %q lie outside of the body", part.name)
		}
		if part.name == "" || !utf8.valid_string(part.name) || !utf8.valid_string(part.filename.? or_else "") {
			complain(body, "this is no name: %q, %q", part.name, part.filename)
		}
	}
	// What was taken is written the way a browser writes it, and read again as the same.
	b := strings.builder_make()
	for part in parts {
		fmt.sbprintf(&b, "%s\r\nContent-Disposition: form-data; name=\"", mark)
		write_name(&b, part.name)
		if filename, is_file := part.filename.?; is_file {
			strings.write_string(&b, "\"; filename=\"")
			write_name(&b, filename)
		}
		strings.write_string(&b, "\"\r\n")
		if part.content_type != "" {
			fmt.sbprintf(&b, "Content-Type: %s\r\n", part.content_type)
		}
		fmt.sbprintf(&b, "\r\n%s\r\n", part.contents)
	}
	fmt.sbprintf(&b, "%s--\r\n", mark)
	again, second := runik.read_multipart(b.buf[:], type)
	compare(body, parts, again, second)
}

look_at_urlencoded :: proc(body: []byte) {
	parts, problem := runik.read_urlencoded(body)
	if problem != "" {
		return
	}
	b := strings.builder_make()
	for part, i in parts {
		if i > 0 {
			strings.write_byte(&b, '&')
		}
		write_encoded(&b, transmute([]byte)part.name)
		strings.write_byte(&b, '=')
		write_encoded(&b, part.contents)
	}
	again, second := runik.read_urlencoded(b.buf[:])
	compare(body, parts, again, second)
}

write_name :: proc(b: ^strings.Builder, name: string) {
	for c in transmute([]byte)name {
		switch c {
		case '"':
			strings.write_string(b, "%22")
		case '\r':
			strings.write_string(b, "%0D")
		case '\n':
			strings.write_string(b, "%0A")
		case:
			strings.write_byte(b, c)
		}
	}
}

write_encoded :: proc(b: ^strings.Builder, text: []byte) {
	for c in text {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
			strings.write_byte(b, c)
		case ' ':
			strings.write_byte(b, '+')
		case:
			fmt.sbprintf(b, "%%%02X", c)
		}
	}
}

compare :: proc(body: []byte, parts, again: []runik.Form_Part, problem: string) {
	if problem != "" || len(parts) != len(again) {
		complain(body, "%d parts were taken. Written again they are %d: %s", len(parts), len(again), problem)
	}
	for part, i in parts {
		other := again[i]
		if part.name != other.name || part.filename != other.filename || part.content_type != other.content_type || string(part.contents) != string(other.contents) {
			complain(body, "%v was taken. Written again it is %v", part, other)
		}
	}
}

complain :: proc(body: []byte, format: string, args: ..any) -> ! {
	fmt.eprintfln("%q", string(body))
	fmt.eprintfln(format, ..args)
	runtime.trap()
}
