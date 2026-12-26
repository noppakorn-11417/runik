#+build !freestanding
// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package teams

import "../../runik"

// router finds the operation for a request, by its number in the contract.
@(private = "file")
router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {
	found.allow = ""
	if runik.goes_on(target, 0) {
		if runik.has_text(target, 0, "/session") {
			if runik.ends(target, 8) { // /session
				found.end = 8
				if method == .POST {return 3}
				if method == .DELETE {return 4}
				runik.other_methods(found, "POST, DELETE, OPTIONS")
			}
		}
		if runik.has_text(target, 0, "/teams") {
			if runik.goes_on(target, 6) {
				if end_1 := runik.number_part(target, 7, &found.values[0]); end_1 > 7 {
					if runik.goes_on(target, end_1) {
						if runik.has_text(target, end_1, "/notes") {
							if runik.ends(target, end_1 + 6) { // /teams/:team/notes
								found.end = end_1 + 6
								if method == .GET {return 5}
								if method == .POST {return 6}
								runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
							}
							if runik.goes_on(target, end_1 + 6) {
								if len(target) > end_1 + 7 {
									if target[end_1 + 7] < 'l' {
										if runik.has_text(target, end_1 + 6, "/all") {
											if runik.ends(target, end_1 + 10) { // /teams/:team/notes/all
												found.end = end_1 + 10
												if method == .GET {return 10}
												if method == .POST {return 11}
												runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
											}
										}
									} else {
										if target[end_1 + 7] < 's' {
											if runik.has_text(target, end_1 + 6, "/live") {
												if runik.ends(target, end_1 + 11) { // /teams/:team/notes/live
													found.end = end_1 + 11
													if method == .GET {return 12}
													runik.other_methods(found, "GET, HEAD, OPTIONS")
												}
											}
										} else {
											if runik.has_text(target, end_1 + 6, "/search") {
												if runik.ends(target, end_1 + 13) { // /teams/:team/notes/search
													found.end = end_1 + 13
													if method == .GET {return 13}
													runik.other_methods(found, "GET, HEAD, OPTIONS")
												}
											}
										}
									}
								}
								if end_2 := runik.number_part(target, end_1 + 7, &found.values[1]); end_2 > end_1 + 7 {
									if runik.ends(target, end_2) { // /teams/:team/notes/:id
										found.end = end_2
										if method == .GET {return 7}
										runik.other_methods(found, "GET, HEAD, OPTIONS")
									}
									if runik.goes_on(target, end_2) {
										if runik.has_text(target, end_2, "/photo") {
											if runik.ends(target, end_2 + 6) { // /teams/:team/notes/:id/photo
												found.end = end_2 + 6
												if method == .PUT {return 8}
												if method == .GET {return 9}
												runik.other_methods(found, "PUT, GET, HEAD, OPTIONS")
											}
										}
									}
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
	runik.routed_by(router, 0x23e4a2aafdf48b1e)
}
