#+build !freestanding
// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package hello

import "../../runik"

// router finds the operation for a request, by its number in the contract.
@(private = "file")
router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {
	found.allow = ""
	if runik.goes_on(target, 0) {
		if runik.has_text(target, 0, "/hello") {
			if runik.ends(target, 6) { // /hello
				found.end = 6
				if method == .GET {return 0}
				runik.other_methods(found, "GET, HEAD, OPTIONS")
			}
			if runik.goes_on(target, 6) {
				if len(target) > 7 {
					if target[7] < 'l' {
						if runik.has_text(target, 6, "/count") {
							if runik.ends(target, 12) { // /hello/count
								found.end = 12
								if method == .POST {return 3}
								runik.other_methods(found, "POST, OPTIONS")
							}
						}
					} else {
						if target[7] < 's' {
							if runik.has_text(target, 6, "/languages") {
								if runik.ends(target, 16) { // /hello/languages
									found.end = 16
									if method == .GET {return 1}
									runik.other_methods(found, "GET, HEAD, OPTIONS")
								}
							}
						} else {
							if runik.has_text(target, 6, "/sum") {
								if runik.ends(target, 10) { // /hello/sum
									found.end = 10
									if method == .POST {return 2}
									runik.other_methods(found, "POST, OPTIONS")
								}
							}
						}
					}
				}
			}
		}
	}
	return -1
}

@(init, private = "file")
use_router :: proc "contextless" () {
	runik.routed_by(router, 0x1ddd0b4951ad5687)
}
