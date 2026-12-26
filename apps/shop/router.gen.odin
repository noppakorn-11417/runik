#+build !freestanding
// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package shop

import "../../runik"

// router finds the operation for a request, by its number in the contract.
@(private = "file")
router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {
	found.allow = ""
	if runik.goes_on(target, 0) {
		if len(target) > 1 {
			if target[1] < 'r' {
				if target[1] < 'o' {
					if runik.has_text(target, 0, "/customers") {
						if runik.ends(target, 10) { // /customers
							found.end = 10
							if method == .POST {return 9}
							runik.other_methods(found, "POST, OPTIONS")
						}
						if runik.goes_on(target, 10) {
							if runik.has_text(target, 10, "/search") {
								if runik.ends(target, 17) { // /customers/search
									found.end = 17
									if method == .GET {return 11}
									runik.other_methods(found, "GET, HEAD, OPTIONS")
								}
							}
							if end_1 := runik.number_part(target, 11, &found.values[0]); end_1 > 11 {
								if runik.goes_on(target, end_1) {
									if runik.has_text(target, end_1, "/ledger") {
										if runik.ends(target, end_1 + 7) { // /customers/:id/ledger
											found.end = end_1 + 7
											if method == .GET {return 10}
											runik.other_methods(found, "GET, HEAD, OPTIONS")
										}
									}
								}
							}
						}
					}
				} else {
					if runik.has_text(target, 0, "/orders") {
						if runik.ends(target, 7) { // /orders
							found.end = 7
							if method == .GET {return 0}
							if method == .POST {return 2}
							runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
						}
						if runik.goes_on(target, 7) {
							if runik.has_text(target, 7, "/send") {
								if runik.ends(target, 12) { // /orders/send
									found.end = 12
									if method == .POST {return 4}
									runik.other_methods(found, "POST, OPTIONS")
								}
							}
							if end_2 := runik.number_part(target, 8, &found.values[0]); end_2 > 8 {
								if runik.ends(target, end_2) { // /orders/:id
									found.end = end_2
									if method == .GET {return 1}
									runik.other_methods(found, "GET, HEAD, OPTIONS")
								}
								if runik.goes_on(target, end_2) {
									if runik.has_text(target, end_2, "/pay") {
										if runik.ends(target, end_2 + 4) { // /orders/:id/pay
											found.end = end_2 + 4
											if method == .POST {return 3}
											runik.other_methods(found, "POST, OPTIONS")
										}
									}
									if runik.has_text(target, end_2, "/comments") {
										if runik.ends(target, end_2 + 9) { // /orders/:id/comments
											found.end = end_2 + 9
											if method == .GET {return 5}
											if method == .POST {return 6}
											runik.other_methods(found, "GET, HEAD, POST, OPTIONS")
										}
									}
								}
							}
						}
					}
				}
			} else {
				if target[1] < 's' {
					if runik.has_text(target, 0, "/reports") {
						if runik.goes_on(target, 8) {
							if runik.has_text(target, 8, "/states") {
								if runik.ends(target, 15) { // /reports/states
									found.end = 15
									if method == .GET {return 7}
									runik.other_methods(found, "GET, HEAD, OPTIONS")
								}
							}
							if runik.has_text(target, 8, "/items") {
								if runik.ends(target, 14) { // /reports/items
									found.end = 14
									if method == .GET {return 8}
									runik.other_methods(found, "GET, HEAD, OPTIONS")
								}
							}
						}
					}
				} else {
					if runik.has_text(target, 0, "/stock") {
						if runik.goes_on(target, 6) {
							if end_3 := runik.text_part(target, 7, &found.values[0]); end_3 > 7 {
								if runik.ends(target, end_3) { // /stock/:item
									found.end = end_3
									if method == .POST {return 12}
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
	runik.routed_by(router, 0x6961a67e2e278497)
}
