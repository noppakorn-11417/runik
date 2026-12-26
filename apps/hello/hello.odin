package hello

import "../../runik"
import "core:fmt"
import "core:strings"

hello_greet :: proc(caps: ^Hello_Greet_Caps, input: Hello_Greet_Request) -> (Greeting, Hello_Greet_Error) {
	if len(input.name) > 1 && strings.to_upper(input.name) == input.name {
		return {}, Too_Loud{"not so loud"}
	}
	return {text = fmt.aprintf("hello, %s", input.name), at = caps.now}, nil
}

hello_sum :: proc(caps: ^Hello_Sum_Caps, input: Hello_Sum_Request) -> (total: Total) {
	for number in input.numbers {
		total.sum += number
	}
	total.count = i32(len(input.numbers))
	return
}

hello_languages :: proc(caps: ^Hello_Languages_Caps, input: Hello_Languages_Request) -> []Language {
	return runik.find(&caps.languages, limit = int(input.limit))
}
