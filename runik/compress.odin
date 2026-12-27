#+build !freestanding
package runik

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash"
import http "http"
import "core:slice"
import "core:strings"

// serve --compress sends answers and files of web as brotli or gzip, to a client that takes that. ./setup builds
// both libraries from pinned sources, and an app has them inside its program. The names below are those of C.
//
// An answer is compressed on the thread that sends it, every time. Each thread keeps its encoders and uses them
// again, so an answer allocates nothing but the room for what it sends. Brotli takes its memory from a region of
// the thread, which is given back after every answer. The region is as large as brotli says its level needs for
// the largest answer, about 1 MB, and libdeflate keeps 844 KB for its compressor: so a thread has at most about
// 1.9 MB of them, and only once a client has asked for each. An encoder that fails, for want of memory or
// anything else, sends the answer as it was.
//
// A file of web is compressed once, when the app opens, at the highest levels of both. It is sent many times.
when ODIN_OS == .Darwin {
	when .Address in ODIN_SANITIZER_FLAGS {
		foreign import brotli "../.odin/brotli/libbrotli_asan.a"
		foreign import libdeflate "../.odin/libdeflate/libdeflate_asan.a"
	} else {
		foreign import brotli "../.odin/brotli/libbrotli.a"
		foreign import libdeflate "../.odin/libdeflate/libdeflate.a"
	}
} else {
	when .Address in ODIN_SANITIZER_FLAGS {
		foreign import brotli {"../.odin/brotli/libbrotli_asan.a", "system:m"}
		foreign import libdeflate "../.odin/libdeflate/libdeflate_asan.a"
	} else {
		foreign import brotli {"../.odin/brotli/libbrotli.a", "system:m"}
		foreign import libdeflate "../.odin/libdeflate/libdeflate.a"
	}
}

// The levels. Those of answers come from measuring lists of rows in JSON, 6.4 KB on average, with the shortest
// time of one core of an M-series Mac for each answer:
//
//   brotli  1: 1504 bytes, 25 µs   2: 1275, 37 µs   3: 1228, 44 µs   4: 1225, 76 µs   5: 1128, 99 µs
//   gzip    1: 1380 bytes, 20 µs   5: 1237, 41 µs   6: 1228, 45 µs   9: 1214, 57 µs
//
// Brotli 2 is about as small as gzip 6, the default of zlib and of libdeflate, in less time. Higher levels make an
// answer a tenth smaller for two or three times the time, which a busy server pays on every request.
@(private)
ANSWER_BROTLI :: 2
@(private)
ANSWER_WINDOW :: 16 // 64 KB, as far back as brotli looks for something it has seen. A list of rows repeats itself sooner
@(private)
ANSWER_GZIP :: 6
@(private)
FILE_BROTLI :: 11
@(private)
FILE_GZIP :: 12

// A shorter answer fits into the first packet anyway, and compressing it costs more time than it saves.
@(private)
SHORTEST_COMPRESSED :: 1024

// Files of web that are text, and so compress. Pictures, fonts, sound, video and archives are compressed already.
@(private)
COMPRESSES :: bit_set[http.Mime_Type]{.Plain, .Css, .Csv, .Html, .Js, .Json, .Svg, .Xml, .Wasm, .Md, .Webmanifest}

// Coding is how an answer goes out: as it is, as gzip or as brotli.
@(private)
Coding :: enum u8 {
	identity,
	gzip,
	br,
}

@(private, rodata)
CODING_NAMES := [Coding]string {
	.identity = "identity",
	.gzip     = "gzip",
	.br       = "br",
}

// Accepted is what the Accept-Encoding of a request says: the weight of each coding in thousandths, 0 for one
// that the client does not take. serve --compress puts it on every request, and without the flag no request
// has it, so nothing is compressed.
@(private)
Accepted :: distinct [Coding]int

// accepted reads Accept-Encoding as RFC 9110 says (12.5.3): codings with an optional weight, in any case, with
// spaces around them, in one line or several. A coding that is not named has the weight of "*", and "x-gzip" is
// gzip. A weight that cannot be read leaves its coding out. The answer as it is has a weight only when it is
// named, through "identity" or "*", and is sent anyway when nothing else is taken: RFC 9110 prefers that to 406.
@(private)
accepted :: proc(ctx: ^http.Ctx) -> (weights: Accepted) {
	named: bit_set[Coding]
	anything := -1 // the weight of "*"
	lines := http.headers_get_all_iterator(&ctx.req.headers, .Accept_Encoding)
	for line in http.headers_get_all_iter(&lines) {
		line := line
		elements: for element in strings.split_iterator(&line, ",") {
			name, _, parameters := strings.partition(element, ";")
			weight := 1000
			for spaced in strings.split_iterator(&parameters, ";") {
				parameter := strings.trim(spaced, " \t")
				if len(parameter) >= 2 && (parameter[0] == 'q' || parameter[0] == 'Q') && parameter[1] == '=' {
					read: bool
					if weight, read = qvalue(parameter[2:]); !read {
						continue elements
					}
				}
			}
			coding: Coding
			name = strings.trim(name, " \t")
			switch {
			case strings.equal_fold(name, "br"):
				coding = .br
			case strings.equal_fold(name, "gzip"), strings.equal_fold(name, "x-gzip"):
				coding = .gzip
			case strings.equal_fold(name, "identity"):
				coding = .identity
			case name == "*":
				anything = weight
				continue
			case:
				continue
			}
			weights[coding] = weight
			named += {coding}
		}
	}
	if anything >= 0 {
		for coding in Coding {
			if coding not_in named {
				weights[coding] = anything
			}
		}
	}
	return
}

// qvalue reads a weight as RFC 9110 writes it: from 0 to 1, with at most three digits after the point.
@(private = "file")
qvalue :: proc(text: string) -> (thousandths: int, ok: bool) {
	if len(text) == 0 || len(text) > 5 || (text[0] != '0' && text[0] != '1') || (len(text) > 1 && text[1] != '.') {
		return
	}
	thousandths = 1000 * int(text[0] - '0')
	scale := 100
	for digit in transmute([]byte)text[min(2, len(text)):] {
		if digit < '0' || digit > '9' {
			return 0, false
		}
		thousandths += scale * int(digit - '0')
		scale /= 10
	}
	return thousandths, thousandths <= 1000
}

// pick is how an answer goes out, of the ways it has: the one the client weighs most, and brotli when it weighs
// both the same, because brotli is smaller. As it is when the client weighs that more, or takes neither.
@(private)
pick :: proc(weights: Accepted, available: bit_set[Coding]) -> Coding {
	best, most := Coding.identity, 0
	for coding in ([?]Coding{.br, .gzip}) {
		if coding in available && weights[coding] > most {
			best, most = coding, weights[coding]
		}
	}
	return .identity if weights[.identity] > most else best
}

// compress gives what goes out for an answer, once its Content-Type is set. That is the body as brotli or gzip
// when serve --compress is on, the client takes one of them, the body is text or JSON, and it is long enough.
// The headers say so, and Vary says that the answer depends on Accept-Encoding. Otherwise it is the body itself.
@(private)
compress :: proc(ctx: ^http.Ctx, body: []byte) -> []byte {
	type, _ := http.response_content_type(ctx)
	coding := coding_for(ctx, type, len(body))
	if coding == .identity {
		return body
	}
	// It lives as long as the request, as the body does. A result that is not shorter is not worth sending.
	out, err := runtime.mem_alloc_non_zeroed(len(body) - 1, 1, http.temp_allocator(ctx))
	if err != nil {
		return body
	}
	size := encode(coding, body, out)
	if size == 0 {
		return body
	}
	http.set_header(ctx, .Content_Encoding, CODING_NAMES[coding])
	return out[:size]
}

// coding_for picks how an answer of this type and length goes out, and puts into its headers what follows from that. A 304 has
// the same headers as the answer that it stands for.
@(private)
coding_for :: proc(ctx: ^http.Ctx, type: string, length: int) -> (coding: Coding) {
	weights := http.context_get(ctx, Accepted)
	if weights == nil || length < SHORTEST_COMPRESSED || !strings.has_prefix(type, "text/") && !strings.has_prefix(type, "application/json") {
		return .identity
	}
	http.headers_add(&ctx.res.headers, .Vary, "Accept-Encoding")
	coding = pick(weights^, {.gzip, .br})
	if etag := http.headers_get(ctx.res.headers, .ETag); coding != .identity && strings.has_prefix(etag, `"`) {
		// These are other bytes than those that the ETag of the handler stands for, see RFC 9110, 8.8.3.3.
		http.set_header(ctx, .ETag, strings.concatenate({"W/", etag}, http.temp_allocator(ctx)))
	}
	return
}

// The encoders of a thread of the server. Brotli takes its memory from the region: a block starts with where the
// block before it starts, so that giving back the last block gives back its room, and the next answer starts at
// the beginning anyway.
@(private, thread_local)
encoders: struct {
	region:  []byte,
	used:    int,
	last:    int, // where the last block that is still taken starts, -1 for none
	refused: bool, // brotli asked for more than there is. Then it may say that it is done, and have left out a part
	deflate: ^Libdeflate_Compressor,
}

// encode writes body into out as the coding says, with the encoders of this thread, and says how much of out it
// took. 0 is when it failed, or did not fit.
@(private)
encode :: proc(coding: Coding, body, out: []byte) -> int {
	switch coding {
	case .identity:
	case .gzip:
		if encoders.deflate == nil {
			if encoders.deflate = libdeflate_alloc_compressor(ANSWER_GZIP); encoders.deflate == nil {
				return 0
			}
		}
		return int(libdeflate_gzip_compress(encoders.deflate, raw_data(body), uint(len(body)), raw_data(out), uint(len(out))))
	case .br:
		if encoders.region == nil {
			size := int(BrotliEncoderEstimatePeakMemoryUsage(ANSWER_BROTLI, ANSWER_WINDOW, MEMORY_LIMIT))
			region, err := runtime.mem_alloc_non_zeroed(size, BLOCK_HEAD, runtime.heap_allocator())
			if err != nil {
				return 0
			}
			encoders.region = region
		}
		encoders.used, encoders.last, encoders.refused = 0, -1, false
		state := BrotliEncoderCreateInstance(take_for_brotli, give_back_for_brotli, nil)
		if state == nil {
			return 0
		}
		defer BrotliEncoderDestroyInstance(state)
		BrotliEncoderSetParameter(state, .Quality, ANSWER_BROTLI)
		BrotliEncoderSetParameter(state, .Lgwin, ANSWER_WINDOW)
		BrotliEncoderSetParameter(state, .Size_Hint, u32(len(body)))
		next_in, next_out := raw_data(body), raw_data(out)
		available_in, available_out := uint(len(body)), uint(len(out))
		if !BrotliEncoderCompressStream(state, .Finish, &available_in, &next_in, &available_out, &next_out, nil) || !BrotliEncoderIsFinished(state) || encoders.refused {
			return 0
		}
		return len(out) - int(available_out)
	}
	return 0
}

@(private = "file")
BLOCK_HEAD :: 16 // where the block before starts, and room to keep what follows aligned

@(private = "file")
take_for_brotli :: proc "c" (_: rawptr, size: c.size_t) -> rawptr {
	if size > c.size_t(len(encoders.region)) {
		encoders.refused = true
		return nil
	}
	start := encoders.used
	end := start + BLOCK_HEAD + (int(size) + BLOCK_HEAD - 1) &~ (BLOCK_HEAD - 1)
	if end > len(encoders.region) {
		encoders.refused = true
		return nil
	}
	(^int)(&encoders.region[start])^ = encoders.last
	encoders.used, encoders.last = end, start
	return &encoders.region[start + BLOCK_HEAD]
}

@(private = "file")
give_back_for_brotli :: proc "c" (_: rawptr, address: rawptr) {
	if address == nil {
		return
	}
	if start := int(uintptr(address) - uintptr(raw_data(encoders.region))) - BLOCK_HEAD; start == encoders.last {
		encoders.used, encoders.last = start, (^int)(&encoders.region[start])^
	}
}

// forget_encoders frees the encoders of this thread. serve calls it when a thread of the server ends.
@(private)
forget_encoders :: proc() {
	if encoders.deflate != nil {
		libdeflate_free_compressor(encoders.deflate)
	}
	runtime.mem_free_bytes(encoders.region, runtime.heap_allocator())
	encoders = {}
}

// compress_file gives a file of web as brotli and as gzip, each with an ETag of its own, when it is text and long
// enough, and when the result is shorter. So a client that has one of them in its cache never gets the other one
// for it, and Range and If-Range, which need a strong ETag, work for each. The ETag stays strong because these
// bytes stay the same for as long as the program runs. ./dev compresses at the levels of answers instead, so that
// it takes over a saved file within a second.
@(private)
compress_file :: proc(file: ^Web_File) {
	if mime, known := http.mime_from_extension(file.path); !known || mime not_in COMPRESSES || len(file.data) < SHORTEST_COMPRESSED {
		return
	}
	brotli_level, gzip_level := FILE_BROTLI, FILE_GZIP
	when DEV {
		brotli_level, gzip_level = ANSWER_BROTLI, ANSWER_GZIP
	}
	room := make([]byte, len(file.data) - 1, runtime.heap_allocator())
	defer delete(room, runtime.heap_allocator())
	window := 10 // the smallest that holds the whole file
	for window < 24 && 1 << uint(window) - 16 < len(file.data) {
		window += 1
	}
	if size := c.size_t(len(room)); BrotliEncoderCompress(c.int(brotli_level), c.int(window), .Generic, uint(len(file.data)), raw_data(file.data), &size, raw_data(room)) {
		file.coded[.br] = {slice.clone(room[:size]), fmt.aprintf(`"%016x-br"`, hash.fnv64a(file.data))}
	}
	if deflate := libdeflate_alloc_compressor(c.int(gzip_level)); deflate != nil {
		if size := libdeflate_gzip_compress(deflate, raw_data(file.data), uint(len(file.data)), raw_data(room), uint(len(room))); size > 0 {
			file.coded[.gzip] = {slice.clone(room[:size]), fmt.aprintf(`"%016x-gzip"`, hash.fnv64a(file.data))}
		}
		libdeflate_free_compressor(deflate)
	}
}

@(private)
Brotli_Encoder :: struct {}
@(private)
Brotli_Parameter :: enum c.int {
	Quality   = 1,
	Lgwin     = 2,
	Size_Hint = 5,
}
@(private)
Brotli_Mode :: enum c.int {
	Generic = 0,
}
@(private)
Brotli_Operation :: enum c.int {
	Finish = 2,
}
@(private)
Brotli_Alloc :: #type proc "c" (opaque: rawptr, size: c.size_t) -> rawptr
@(private)
Brotli_Free :: #type proc "c" (opaque: rawptr, address: rawptr)
@(private)
Libdeflate_Compressor :: struct {}
@(private)
Libdeflate_Decompressor :: struct {}

@(private, default_calling_convention = "c")
foreign brotli {
	BrotliEncoderCreateInstance :: proc(alloc: Brotli_Alloc, free: Brotli_Free, opaque: rawptr) -> ^Brotli_Encoder ---
	BrotliEncoderSetParameter :: proc(state: ^Brotli_Encoder, parameter: Brotli_Parameter, value: u32) -> b32 ---
	BrotliEncoderCompressStream :: proc(state: ^Brotli_Encoder, operation: Brotli_Operation, available_in: ^c.size_t, next_in: ^[^]byte, available_out: ^c.size_t, next_out: ^[^]byte, total_out: ^c.size_t) -> b32 ---
	BrotliEncoderIsFinished :: proc(state: ^Brotli_Encoder) -> b32 ---
	BrotliEncoderDestroyInstance :: proc(state: ^Brotli_Encoder) ---
	BrotliEncoderEstimatePeakMemoryUsage :: proc(quality, lgwin: c.int, input_size: c.size_t) -> c.size_t ---
	BrotliEncoderCompress :: proc(quality, lgwin: c.int, mode: Brotli_Mode, input_size: c.size_t, input: [^]byte, encoded_size: ^c.size_t, encoded: [^]byte) -> b32 ---
	// For the tests: 1 is success.
	BrotliDecoderDecompress :: proc(encoded_size: c.size_t, encoded: [^]byte, decoded_size: ^c.size_t, decoded: [^]byte) -> c.int ---
}

@(private, default_calling_convention = "c")
foreign libdeflate {
	libdeflate_alloc_compressor :: proc(level: c.int) -> ^Libdeflate_Compressor ---
	libdeflate_gzip_compress :: proc(compressor: ^Libdeflate_Compressor, input: rawptr, input_size: c.size_t, output: rawptr, output_room: c.size_t) -> c.size_t ---
	libdeflate_free_compressor :: proc(compressor: ^Libdeflate_Compressor) ---
	// For the tests: 0 is success.
	libdeflate_alloc_decompressor :: proc() -> ^Libdeflate_Decompressor ---
	libdeflate_gzip_decompress :: proc(decompressor: ^Libdeflate_Decompressor, input: rawptr, input_size: c.size_t, output: rawptr, output_room: c.size_t, output_size: ^c.size_t) -> c.int ---
	libdeflate_free_decompressor :: proc(decompressor: ^Libdeflate_Decompressor) ---
}
