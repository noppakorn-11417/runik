#+build !freestanding
// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package notes

import "../../runik"

// router finds the operation for a request, by its number in the contract.
@(private = "file")
router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {
	found.allow = ""
	if runik.goes_on(target, 0) {
		if runik.has_text(target, 0, "/notes") {
			if runik.ends(target, 6) { // /notes
				found.end = 6
				if method == .GET {return 0}
				if method == .POST {return 2}
				runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
			}
			if runik.goes_on(target, 6) {
				if end_1 := runik.number_part(target, 7, &found.values[0]); end_1 > 7 {
					if runik.ends(target, end_1) { // /notes/:id
						found.end = end_1
						if method == .GET {return 1}
						if method == .PATCH {return 3}
						if method == .DELETE {return 4}
						runik.other_methods(found, "GET, HEAD, PATCH, DELETE, OPTIONS")
					}
				}
			}
		}
	}
	return -1
}

@(init, private = "file")
use_router :: proc "contextless" () {
	runik.routed_by(router, 0x1960974593a1b8b8)
}
