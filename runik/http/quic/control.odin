package quic

// Control_Stream reads along on the control stream of a client, before nghttp3 does. RFC 9114 names five errors there that
// nghttp3 lets through, or calls by another name. Everything else is left to it.
Control_Stream :: struct {
	step:         Control_Step,
	missing:      u8, // bytes of the number that is being read
	is_value:     bool, // the next number belongs to the setting before
	has_settings: bool,
	number:       u64,
	type, left:   u64, // of the frame, and of its payload
	ids:          [16]u64, // of the settings
	count:        int,
	pushes:       u64, // one more than the last MAX_PUSH_ID
}

Control_Step :: enum u8 {
	Type,
	Length,
	Numbers, // a payload that has nothing else
	Skip, // any other payload
	Done, // nghttp3 ends the connection here
}

@(private) FRAME_CANCEL_PUSH :: 0x03
@(private) FRAME_SETTINGS    :: 0x04
@(private) FRAME_GOAWAY      :: 0x07
@(private) FRAME_MAX_PUSH_ID :: 0x0d

// A frame of numbers that says it is longer than this is refused before its payload is there.
@(private) MOST_NUMBERS :: 4096

// control_read takes what comes behind the type of the stream, in pieces of any size. It gives an error of HTTP/3, or 0.
control_read :: proc "contextless" (k: ^Control_Stream, data: []u8) -> (code: u64) {
	data := data
	for len(data) > 0 && k.step != .Done {
		if k.step == .Skip {
			n := min(u64(len(data)), k.left)
			k.left -= n
			data = data[n:]
			if k.left == 0 {
				k.step = .Type
			}
			continue
		}
		b := data[0]
		data = data[1:]
		if k.missing == 0 {
			k.missing, k.number = 1 << (b >> 6), u64(b & 0x3f)
		} else {
			k.number = k.number << 8 | u64(b)
		}
		k.missing -= 1
		if k.step == .Numbers {
			k.left -= 1
			if k.missing > 0 && k.left == 0 {
				return H3_FRAME_ERROR
			}
		}
		if k.missing == 0 {
			if bad := control_number(k); bad != 0 {
				return bad
			}
		}
	}
	return 0
}

// control_number is called when a number is complete.
@(private)
control_number :: proc "contextless" (k: ^Control_Stream) -> (code: u64) {
	#partial switch k.step {
	case .Type:
		k.type, k.step = k.number, .Length
	case .Length:
		k.left = k.number
		switch {
		case k.has_settings == (k.type == FRAME_SETTINGS): // the first frame has to be SETTINGS, and no other one
			k.step = .Done
		case k.type == FRAME_SETTINGS, k.type == FRAME_CANCEL_PUSH, k.type == FRAME_GOAWAY, k.type == FRAME_MAX_PUSH_ID:
			k.has_settings = true
			if k.left > MOST_NUMBERS {
				return H3_EXCESSIVE_LOAD
			}
			if k.left == 0 && k.type != FRAME_SETTINGS {
				return H3_FRAME_ERROR
			}
			k.step = .Numbers if k.left > 0 else .Type
		case:
			k.step = .Skip if k.left > 0 else .Type
		}
	case .Numbers:
		if k.type == FRAME_SETTINGS {
			if !k.is_value {
				for id in k.ids[:k.count] {
					if id == k.number {
						return H3_SETTINGS_ERROR
					}
				}
				if k.count < len(k.ids) {
					k.ids[k.count] = k.number
					k.count += 1
				}
			}
			k.is_value = !k.is_value
			if k.left == 0 {
				if k.is_value {
					return H3_FRAME_ERROR
				}
				k.step = .Type
			}
			return 0
		}
		if k.left > 0 { // there is one number in all the others
			return H3_FRAME_ERROR
		}
		k.step = .Type
		switch k.type {
		case FRAME_CANCEL_PUSH: // we never push anything
			return H3_ID_ERROR
		case FRAME_MAX_PUSH_ID:
			if k.number + 1 < k.pushes {
				return H3_ID_ERROR
			}
			k.pushes = k.number + 1
		}
	}
	return 0
}
