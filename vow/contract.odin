package vow

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strings"

// contract writes what every signature promises. It is manifest.txt.
@(private)
contract :: proc(app: ^App) -> string {
	b := strings.builder_make()
	types: [dynamic]^runtime.Type_Info
	for &r in app.routes {
		fmt.sbprintf(&b, "%-45s %s\n", r.pattern, r.name)
		write_request(&b, &r, &types)

		needs, outs, effects, refusals: [dynamic]string
		for side in r.needs {
			#partial switch side.kind {
			case .Read:
				append(&needs, fmt.aprintf("read %v", side.type))
				collect(&types, type_info_of(side.type))
			case .Fresh:
				append(&needs, fmt.aprintf("fresh %v id", side.type))
			}
		}
		if r.request.type != nil {
			append(&refusals, "400 Invalid")
		}
		for side in r.gives {
			#partial switch side.kind {
			case .Body:
				append(&outs, fmt.aprintf("%v", side.type))
				collect(&types, type_info_of(side.type))
			case .Put, .Del:
				append(&effects, fmt.aprintf("%s %s%v", "put" if side.kind == .Put else "del", "[]" if side.many else "", side.type))
				collect(&types, type_info_of(side.type))
			case .Refusal:
				for variant in refusals_in(side) {
					kind := refusal_kind(variant.id)
					text := fmt.aprintf("%d %s", kind.status, kind.name)
					if !slice.contains(refusals[:], text) {
						append(&refusals, text)
					}
				}
			}
		}
		slice.sort(refusals[:])
		write_part(&b, "need", needs[:])
		write_part(&b, "out", outs[:])
		write_part(&b, "fx", effects[:])
		write_part(&b, "err", refusals[:])
		strings.write_byte(&b, '\n')
	}

	slice.sort_by(types[:], proc(a, b: ^runtime.Type_Info) -> bool {
		return type_name(a) < type_name(b)
	})
	strings.write_string(&b, "types\n")
	for type in types {
		#partial switch t in runtime.type_info_base(type).variant {
		case ^runtime.Type_Info_Struct:
			fields: [dynamic]string
			for i in 0 ..< t.field_count {
				append(&fields, fmt.aprintf("%s: %s", t.names[i], type_text(t.types[i])))
			}
			fmt.sbprintf(&b, "  %s {{ %s }}\n", type_name(type), strings.join(fields[:], ", "))
		case ^runtime.Type_Info_Enum:
			fmt.sbprintf(&b, "  %s enum {{ %s }}\n", type_name(type), strings.join(t.names, ", "))
		}
	}
	return strings.to_string(b)
}

@(private)
write_request :: proc(b: ^strings.Builder, r: ^Route, types: ^[dynamic]^runtime.Type_Info) {
	if r.request.type == nil {
		return
	}
	label := "in"
	for field in reflect.struct_fields_zipped(r.request.type) {
		fmt.sbprintf(b, "  %-5s %s: %s", label, field.name, type_text(field.type))
		if in_path(r, field.name) {
			strings.write_string(b, "  (path)")
		}
		if rule := reflect.struct_tag_get(field.tag, "rule"); rule != "" {
			fmt.sbprintf(b, "  %s", rule)
		}
		strings.write_byte(b, '\n')
		collect(types, field.type)
		label = ""
	}
}

@(private)
write_part :: proc(b: ^strings.Builder, label: string, parts: []string) {
	if len(parts) > 0 {
		fmt.sbprintf(b, "  %-5s %s\n", label, strings.join(parts, ", "))
	}
}

// collect gathers the named structs and enums a reader would have to look up.
@(private)
collect :: proc(types: ^[dynamic]^runtime.Type_Info, type: ^runtime.Type_Info) {
	#partial switch t in runtime.type_info_base(type).variant {
	case ^runtime.Type_Info_Union:
		collect(types, t.variants[0])
	case ^runtime.Type_Info_Slice:
		collect(types, t.elem)
	case ^runtime.Type_Info_Enum:
		if !slice.contains(types[:], type) {
			append(types, type)
		}
	case ^runtime.Type_Info_Struct:
		if !slice.contains(types[:], type) {
			append(types, type)
			for i in 0 ..< t.field_count {
				collect(types, t.types[i])
			}
		}
	}
}

@(private)
type_name :: proc(type: ^runtime.Type_Info) -> string {
	named, _ := type.variant.(^runtime.Type_Info_Named)
	return named.name if named != nil else "struct"
}
