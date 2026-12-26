#+build !freestanding
// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package arena

import "../../runik"

// router finds the operation for a request, by its number in the contract.
@(private = "file")
router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {
	found.allow = ""
	if runik.goes_on(target, 0) {
		if len(target) > 1 {
			if target[1] < 'f' {
				if target[1] < 'd' {
					if target[1] < 'b' {
						if runik.has_text(target, 0, "/async-db") {
							if runik.ends(target, 9) { // /async-db
								found.end = 9
								if method == .GET {return 2}
								runik.other_methods(found, "GET, HEAD, OPTIONS")
							}
						}
					} else {
						if runik.has_text(target, 0, "/baseline11") {
							if runik.ends(target, 11) { // /baseline11
								found.end = 11
								if method == .GET {return 0}
								if method == .POST {return 1}
								runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
							}
						}
					}
				} else {
					if target[1] < 'e' {
						if runik.has_text(target, 0, "/delay") {
							if runik.goes_on(target, 6) {
								if end_1 := runik.number_part(target, 7, &found.values[0]); end_1 > 7 {
									if runik.ends(target, end_1) { // /delay/:ms
										found.end = end_1
										if method == .GET {return 4}
										runik.other_methods(found, "GET, HEAD, OPTIONS")
									}
								}
							}
						}
					} else {
						if runik.has_text(target, 0, "/echo") {
							if runik.ends(target, 5) { // /echo
								found.end = 5
								if method == .POST {return 7}
								runik.other_methods(found, "POST, OPTIONS")
							}
						}
					}
				}
			} else {
				if target[1] < 's' {
					if target[1] < 'j' {
						if runik.has_text(target, 0, "/fortunes") {
							if runik.ends(target, 9) { // /fortunes
								found.end = 9
								if method == .GET {return 3}
								runik.other_methods(found, "GET, HEAD, OPTIONS")
							}
						}
					} else {
						if runik.has_text(target, 0, "/json") {
							if runik.ends(target, 5) { // /json
								found.end = 5
								if method == .POST {return 6}
								runik.other_methods(found, "POST, OPTIONS")
							}
							if runik.goes_on(target, 5) {
								if end_2 := runik.number_part(target, 6, &found.values[0]); end_2 > 6 {
									if runik.ends(target, end_2) { // /json/:count
										found.end = end_2
										if method == .GET {return 5}
										runik.other_methods(found, "GET, HEAD, OPTIONS")
									}
								}
							}
						}
					}
				} else {
					if target[1] < 'w' {
						if runik.has_text(target, 0, "/spec") {
							if runik.ends(target, 5) { // /spec
								found.end = 5
								if method == .GET {return 9}
								if method == .POST {return 10}
								runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
							}
							if runik.goes_on(target, 5) {
								if runik.has_text(target, 5, "/headers") {
									if runik.ends(target, 13) { // /spec/headers
										found.end = 13
										if method == .GET {return 11}
										if method == .POST {return 12}
										runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
									}
								}
							}
						}
					} else {
						if runik.has_text(target, 0, "/ws") {
							if runik.ends(target, 3) { // /ws
								found.end = 3
								if method == .GET {return 8}
								runik.other_methods(found, "GET, HEAD, OPTIONS")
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
	runik.routed_by(router, 0x0338256233475448)
}
