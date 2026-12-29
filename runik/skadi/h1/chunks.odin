package skadi_h1

// Chunks is a body in pieces, read byte by byte where it is not data. Whatever comes, and however it is cut, it goes on where it was.
Chunks :: struct {
	state:  enum u8 { Size, Size_On, Extension, Size_End, Data, Data_CR, Data_LF, Line, Name, Value, Value_End, End },
	left:   int,         // of the chunk
	size:   int,         // of the body, with this chunk
	around: int,         // bytes that are not of the body
	status: int,
	tail:   ^[dynamic]u8,   // where the fields behind the last chunk go
}

What :: enum u8 { More, Piece, End, Failed }

// next goes on at `at` until it has a piece of the body, or its end.
next :: proc(c: ^Common, k: ^Chunks, data: []u8, at: ^int) -> (piece: []u8, what: What) {
	wrong :: proc(k: ^Chunks, status: int) -> ([]u8, What) { k.status = status; return nil, .Failed }
	for i := at^; i < len(data); {
		if k.state == .Data {
			n := min(k.left, len(data) - i)
			k.left -= n
			if k.left == 0 { k.state = .Data_CR }
			at^ = i + n
			return data[i:][:n], .Piece
		}
		b := data[i]
		i += 1
		k.around += 1
		if k.state >= .Line && !(k.state == .Line && b == '\r') && k.state != .End {
			if len(k.tail) >= c.extra_max { return wrong(k, 413) }
			if n, _ := append(k.tail, b); n == 0 { return wrong(k, 500) }
		}
		if k.around > c.extra_max + 8 * k.size && !planted(c, .Extra_Not_Counted) { return wrong(k, 413) }
		switch k.state {
		case .Size, .Size_On:
			d := hex(b)
			switch {
			case d >= 0:
				// A number that nobody can mean is a mistake, and not a body that is too large.
				if k.left >> 58 != 0 { return wrong(k, 400) }
				k.left = k.left << 4 | d
				k.state = .Size_On
			case k.state == .Size || b != '\r' && b != ';': return wrong(k, 400)
			case k.size + k.left > c.body_max: return wrong(k, 413)
			case: k.state = .Size_End if b == '\r' else .Extension
			}
		case .Extension: if b == '\r' { k.state = .Size_End } else if !in_a_value(b) { return wrong(k, 400) }
		case .Size_End:
			if b != '\n' { return wrong(k, 400) }
			k.size += k.left
			k.state = .Data if k.left > 0 else .Line
			if k.left == 0 && planted(c, .Trailers_Are_A_Request) { k.state = .End; at^ = i + 2 if i + 2 <= len(data) else len(data); return nil, .End }
		case .Data:
		case .Data_CR: if b != '\r' { return wrong(k, 400) }; k.state = .Data_LF
		case .Data_LF: if b != '\n' { return wrong(k, 400) }; k.state = .Size
		// Trailers: fields behind the body. They are read as strictly as those in front of it.
		case .Line:
			if b == '\r' { k.state = .End } else if in_a_name(b) { k.state = .Name } else { return wrong(k, 400) }
		case .Name: if b == ':' { k.state = .Value } else if !in_a_name(b) { return wrong(k, 400) }
		case .Value: if b == '\r' { k.state = .Value_End } else if !in_a_value(b) { return wrong(k, 400) }
		case .Value_End: if b != '\n' { return wrong(k, 400) }; k.state = .Line
		case .End:
			if b != '\n' { return wrong(k, 400) }
			at^ = i
			return nil, .End
		}
	}
	return nil, .More
}

@(private)
in_a_value :: #force_inline proc(b: u8) -> bool { return b >= 0x20 && b != 0x7f || b == '\t' }

@(private)
in_a_name :: #force_inline proc(b: u8) -> bool {
	switch b {
	case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~', '0' ..= '9', 'A' ..= 'Z', 'a' ..= 'z': return true
	}
	return false
}

@(private)
hex :: #force_inline proc(c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}
