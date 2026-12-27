#+build !freestanding
// Generated from contract.tsp. Do not edit: change contract.tsp and run ./generate.
package everything

import "../../../runik"

// router finds the operation for a request, by its number in the contract.
@(private = "file")
router :: proc "contextless" (target: string, method: runik.Method, found: ^runik.Found) -> int {
	found.allow = ""
	if runik.goes_on(target, 0) {
		if len(target) > 1 {
			if target[1] < 'l' {
				if target[1] < 'e' {
					if target[1] < 'b' {
						if runik.has_text(target, 0, "/add") {
							if runik.ends(target, 4) { // /add
								found.end = 4
								if method == .POST {return 8}
								runik.other_methods(found, "POST, OPTIONS")
							}
						}
						if runik.has_text(target, 0, "/anything") {
							if runik.ends(target, 9) { // /anything
								found.end = 9
								if method == .POST {return 11}
								runik.other_methods(found, "POST, OPTIONS")
							}
						}
					} else {
						if target[1] < 'c' {
							if runik.has_text(target, 0, "/browser") {
								if runik.ends(target, 8) { // /browser
									found.end = 8
									if method == .POST {return 26}
									if method == .GET {return 27}
									if method == .PUT {return 28}
									if method == .DELETE {return 29}
									runik.other_methods(found, "POST, GET, HEAD, PUT, DELETE, OPTIONS")
								}
							}
						} else {
							if runik.has_text(target, 0, "/customers") {
								if runik.goes_on(target, 10) {
									if end_1 := runik.number_part(target, 11, &found.values[0]); end_1 > 11 {
										if runik.ends(target, end_1) { // /customers/:id
											found.end = end_1
											if method == .PATCH {return 21}
											runik.other_methods(found, "PATCH, OPTIONS")
										}
										if runik.goes_on(target, end_1) {
											if runik.has_text(target, end_1, "/password") {
												if runik.ends(target, end_1 + 9) { // /customers/:id/password
													found.end = end_1 + 9
													if method == .PUT {return 22}
													runik.other_methods(found, "PUT, OPTIONS")
												}
											}
											if runik.has_text(target, end_1, "/orders") {
												if runik.goes_on(target, end_1 + 7) {
													if end_2 := runik.number_part(target, end_1 + 8, &found.values[1]); end_2 > end_1 + 8 {
														if runik.ends(target, end_2) { // /customers/:customer/orders/:id
															found.end = end_2
															if method == .GET {return 30}
															runik.other_methods(found, "GET, HEAD, OPTIONS")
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
				} else {
					if target[1] < 'h' {
						if target[1] < 'f' {
							if runik.has_text(target, 0, "/echo") {
								if runik.ends(target, 5) { // /echo
									found.end = 5
									if method == .POST {return 9}
									runik.other_methods(found, "POST, OPTIONS")
								}
							}
						} else {
							if runik.has_text(target, 0, "/forms") {
								if runik.ends(target, 6) { // /forms
									found.end = 6
									if method == .PUT {return 44}
									runik.other_methods(found, "PUT, OPTIONS")
								}
								if runik.goes_on(target, 6) {
									if end_3 := runik.number_part(target, 7, &found.values[0]); end_3 > 7 {
										if runik.ends(target, end_3) { // /forms/:id
											found.end = end_3
											if method == .POST {return 43}
											runik.other_methods(found, "POST, OPTIONS")
										}
										if runik.goes_on(target, end_3) {
											if runik.has_text(target, end_3, "/press") {
												if runik.ends(target, end_3 + 6) { // /forms/:id/press
													found.end = end_3 + 6
													if method == .POST {return 45}
													runik.other_methods(found, "POST, OPTIONS")
												}
											}
										}
									}
								}
							}
							if runik.has_text(target, 0, "/files") {
								if runik.goes_on(target, 6) {
									if runik.has_text(target, 6, "/bare") {
										if runik.ends(target, 11) { // /files/bare
											found.end = 11
											if method == .GET {return 48}
											runik.other_methods(found, "GET, HEAD, OPTIONS")
										}
									}
									if end_4 := runik.number_part(target, 7, &found.values[0]); end_4 > 7 {
										if runik.ends(target, end_4) { // /files/:id
											found.end = end_4
											if method == .PUT {return 46}
											if method == .GET {return 47}
											runik.other_methods(found, "PUT, GET, HEAD, OPTIONS")
										}
									}
								}
							}
						}
					} else {
						if target[1] < 'k' {
							if runik.has_text(target, 0, "/headers") {
								if runik.ends(target, 8) { // /headers
									found.end = 8
									if method == .POST {return 32}
									if method == .PUT {return 33}
									runik.other_methods(found, "POST, PUT, OPTIONS")
								}
								if runik.goes_on(target, 8) {
									if len(target) > 9 {
										if target[9] < 'd' {
											if target[9] < 'b' {
												if runik.has_text(target, 8, "/away") {
													if runik.ends(target, 13) { // /headers/away
														found.end = 13
														if method == .GET {return 40}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
												}
											} else {
												if target[9] < 'c' {
													if runik.has_text(target, 8, "/back") {
														if runik.ends(target, 13) { // /headers/back
															found.end = 13
															if method == .POST {return 39}
															runik.other_methods(found, "POST, OPTIONS")
														}
													}
												} else {
													if runik.has_text(target, 8, "/csv") {
														if runik.ends(target, 12) { // /headers/csv
															found.end = 12
															if method == .GET {return 37}
															runik.other_methods(found, "GET, HEAD, OPTIONS")
														}
													}
													if runik.has_text(target, 8, "/count") {
														if runik.ends(target, 14) { // /headers/count
															found.end = 14
															if method == .POST {return 41}
															runik.other_methods(found, "POST, OPTIONS")
														}
													}
												}
											}
										} else {
											if target[9] < 'l' {
												if target[9] < 'f' {
													if runik.has_text(target, 8, "/drawing") {
														if runik.ends(target, 16) { // /headers/drawing
															found.end = 16
															if method == .GET {return 38}
															runik.other_methods(found, "GET, HEAD, OPTIONS")
														}
													}
												} else {
													if runik.has_text(target, 8, "/flat") {
														if runik.ends(target, 13) { // /headers/flat
															found.end = 13
															if method == .POST {return 34}
															runik.other_methods(found, "POST, OPTIONS")
														}
													}
												}
											} else {
												if target[9] < 'n' {
													if runik.has_text(target, 8, "/later") {
														if runik.ends(target, 14) { // /headers/later
															found.end = 14
															if method == .POST {return 35}
															runik.other_methods(found, "POST, OPTIONS")
														}
													}
												} else {
													if runik.has_text(target, 8, "/nothing") {
														if runik.ends(target, 16) { // /headers/nothing
															found.end = 16
															if method == .POST {return 36}
															runik.other_methods(found, "POST, OPTIONS")
														}
													}
												}
											}
										}
									}
									if end_5 := runik.number_part(target, 9, &found.values[0]); end_5 > 9 {
										if runik.ends(target, end_5) { // /headers/:id
											found.end = end_5
											if method == .GET {return 31}
											runik.other_methods(found, "GET, HEAD, OPTIONS")
										}
										if runik.goes_on(target, end_5) {
											if runik.has_text(target, end_5, "/page") {
												if runik.ends(target, end_5 + 5) { // /headers/:id/page
													found.end = end_5 + 5
													if method == .GET {return 42}
													runik.other_methods(found, "GET, HEAD, OPTIONS")
												}
											}
										}
									}
								}
							}
						} else {
							if runik.has_text(target, 0, "/keep") {
								if runik.ends(target, 5) { // /keep
									found.end = 5
									if method == .POST {return 12}
									runik.other_methods(found, "POST, OPTIONS")
								}
							}
						}
					}
				}
			} else {
				if target[1] < 'p' {
					if target[1] < 'n' {
						if runik.has_text(target, 0, "/lines") {
							if runik.ends(target, 6) { // /lines
								found.end = 6
								if method == .PUT {return 10}
								runik.other_methods(found, "PUT, OPTIONS")
							}
						}
					} else {
						if target[1] < 'o' {
							if runik.has_text(target, 0, "/numbers") {
								if runik.ends(target, 8) { // /numbers
									found.end = 8
									if method == .POST {return 7}
									runik.other_methods(found, "POST, OPTIONS")
								}
							}
						} else {
							if runik.has_text(target, 0, "/orders") {
								if runik.ends(target, 7) { // /orders
									found.end = 7
									if method == .POST {return 14}
									if method == .GET {return 15}
									runik.other_methods(found, "POST, GET, HEAD, OPTIONS")
								}
								if runik.goes_on(target, 7) {
									if end_6 := runik.number_part(target, 8, &found.values[0]); end_6 > 8 {
										if runik.ends(target, end_6) { // /orders/:id
											found.end = end_6
											if method == .GET {return 16}
											if method == .DELETE {return 20}
											runik.other_methods(found, "GET, HEAD, DELETE, OPTIONS")
										}
										if runik.goes_on(target, end_6) {
											if len(target) > end_6 + 3 {
												if target[end_6 + 3] < 'n' {
													if runik.has_text(target, end_6, "/page") {
														if runik.ends(target, end_6 + 5) { // /orders/:id/page
															found.end = end_6 + 5
															if method == .GET {return 17}
															runik.other_methods(found, "GET, HEAD, OPTIONS")
														}
													}
												} else {
													if target[end_6 + 3] < 'y' {
														if runik.has_text(target, end_6, "/lines") {
															if runik.goes_on(target, end_6 + 6) {
																if end_7 := runik.number_part(target, end_6 + 7, &found.values[1]); end_7 > end_6 + 7 {
																	if runik.ends(target, end_7) { // /orders/:id/lines/:lineNumber
																		found.end = end_7
																		if method == .PUT {return 18}
																		runik.other_methods(found, "PUT, OPTIONS")
																	}
																}
															}
														}
													} else {
														if runik.has_text(target, end_6, "/pay") {
															if runik.ends(target, end_6 + 4) { // /orders/:id/pay
																found.end = end_6 + 4
																if method == .POST {return 19}
																runik.other_methods(found, "POST, OPTIONS")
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
				} else {
					if target[1] < 't' {
						if target[1] < 'r' {
							if runik.has_text(target, 0, "/ping") {
								if runik.ends(target, 5) { // /ping
									found.end = 5
									if method == .GET {return 13}
									runik.other_methods(found, "GET, HEAD, OPTIONS")
								}
							}
						} else {
							if runik.has_text(target, 0, "/rows") {
								if runik.goes_on(target, 5) {
									if len(target) > 7 {
										if target[7] < 'r' {
											if target[7] < 'o' {
												if runik.has_text(target, 5, "/little") {
													if runik.ends(target, 12) { // /rows/little
														found.end = 12
														if method == .POST {return 54}
														runik.other_methods(found, "POST, OPTIONS")
													}
												}
											} else {
												if runik.has_text(target, 5, "/count") {
													if runik.ends(target, 11) { // /rows/count
														found.end = 11
														if method == .POST {return 50}
														runik.other_methods(found, "POST, OPTIONS")
													}
												}
											}
										} else {
											if target[7] < 'u' {
												if runik.has_text(target, 5, "/orders") {
													if runik.ends(target, 12) { // /rows/orders
														found.end = 12
														if method == .GET {return 51}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
													if runik.goes_on(target, 12) {
														if runik.has_text(target, 12, "/numbers") {
															if runik.ends(target, 20) { // /rows/orders/numbers
																found.end = 20
																if method == .GET {return 52}
																runik.other_methods(found, "GET, HEAD, OPTIONS")
															}
														}
													}
												}
											} else {
												if runik.has_text(target, 5, "/customers.csv") {
													if runik.ends(target, 19) { // /rows/customers.csv
														found.end = 19
														if method == .GET {return 53}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
												}
											}
										}
									}
									if end_8 := runik.number_part(target, 6, &found.values[0]); end_8 > 6 {
										if runik.goes_on(target, end_8) {
											if runik.has_text(target, end_8, "/orders") {
												if runik.ends(target, end_8 + 7) { // /rows/:customer/orders
													found.end = end_8 + 7
													if method == .POST {return 49}
													runik.other_methods(found, "POST, OPTIONS")
												}
											}
										}
									}
								}
							}
						}
					} else {
						if target[1] < 'v' {
							if runik.has_text(target, 0, "/talk") {
								if runik.goes_on(target, 5) {
									if len(target) > 6 {
										if target[6] < 'h' {
											if target[6] < 'e' {
												if runik.has_text(target, 5, "/clock") {
													if runik.ends(target, 11) { // /talk/clock
														found.end = 11
														if method == .GET {return 60}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
												}
											} else {
												if runik.has_text(target, 5, "/echo") {
													if runik.ends(target, 10) { // /talk/echo
														found.end = 10
														if method == .GET {return 56}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
												}
											}
										} else {
											if target[6] < 't' {
												if runik.has_text(target, 5, "/hammer") {
													if runik.ends(target, 12) { // /talk/hammer
														found.end = 12
														if method == .GET {return 61}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
												}
											} else {
												if runik.has_text(target, 5, "/tick") {
													if runik.ends(target, 10) { // /talk/tick
														found.end = 10
														if method == .GET {return 57}
														runik.other_methods(found, "GET, HEAD, OPTIONS")
													}
												}
											}
										}
									}
									if end_9 := runik.number_part(target, 6, &found.values[0]); end_9 > 6 {
										if runik.goes_on(target, end_9) {
											if runik.has_text(target, end_9, "/orders") {
												if runik.ends(target, end_9 + 7) { // /talk/:customer/orders
													found.end = end_9 + 7
													if method == .GET {return 55}
													if method == .PUT {return 59}
													runik.other_methods(found, "GET, HEAD, PUT, OPTIONS")
												}
											}
											if runik.has_text(target, end_9, "/live") {
												if runik.ends(target, end_9 + 5) { // /talk/:customer/live
													found.end = end_9 + 5
													if method == .GET {return 58}
													runik.other_methods(found, "GET, HEAD, OPTIONS")
												}
											}
										}
									}
								}
							}
						} else {
							if runik.has_text(target, 0, "/visit") {
								if runik.ends(target, 6) { // /visit
									found.end = 6
									if method == .POST {return 23}
									if method == .GET {return 24}
									if method == .PUT {return 25}
									runik.other_methods(found, "POST, GET, HEAD, PUT, OPTIONS")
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
	runik.routed_by(router, 0xbeedd8758c6227c8)
}
