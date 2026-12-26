// Reads forms from its input with the reader of Runik and writes what is in them, for compare.py: a line for each form.
package read_forms

import runik "fuzz_root:runik"
import "core:bufio"
import "core:encoding/hex"
import "core:fmt"
import "core:io"
import "core:os"

main :: proc() {
	in_buffer: bufio.Reader
	bufio.reader_init(&in_buffer, os.to_reader(os.stdin), 1 << 16)
	in_ := bufio.reader_to_stream(&in_buffer)
	out: bufio.Writer
	bufio.writer_init(&out, os.to_writer(os.stdout), 1 << 16)
	defer bufio.writer_flush(&out)
	context.allocator = context.temp_allocator
	for {
		type, is_there := read_block(in_)
		if !is_there {
			return
		}
		body, _ := read_block(in_)
		parts: []runik.Form_Part
		problem: string
		if string(type) == "application/x-www-form-urlencoded" {
			parts, problem = runik.read_urlencoded(body)
		} else {
			parts, problem = runik.read_multipart(body, string(type))
		}
		to := bufio.writer_to_writer(&out)
		if problem != "" {
			fmt.wprintfln(to, "no %s", problem)
		} else {
			fmt.wprint(to, "ok")
			for part in parts {
				filename, is_file := part.filename.?
				fmt.wprintf(to, " %s|%s%s|%s|%s", hexed(part.name), "=" if is_file else "", hexed(filename), hexed(part.content_type), hexed(string(part.contents)))
			}
			fmt.wprintln(to)
		}
		free_all(context.temp_allocator)
	}
}

hexed :: proc(text: string) -> string {
	return string(hex.encode(transmute([]byte)text))
}

// read_block reads a length of four bytes, the low one first, and as many bytes behind it.
read_block :: proc(from: io.Stream) -> (block: []byte, ok: bool) {
	size: [4]byte
	if _, err := io.read_full(from, size[:]); err != nil {
		return nil, false
	}
	block = make([]byte, int(transmute(u32le)size))
	_, err := io.read_full(from, block)
	return block, err == nil
}
