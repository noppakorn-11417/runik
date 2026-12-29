package skadi_h1

// reason is what stands behind the status. Nobody has to read it, and one that is not known here has none.
reason :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 201: return "Created"
	case 202: return "Accepted"
	case 203: return "Non-Authoritative Information"
	case 204: return "No Content"
	case 205: return "Reset Content"
	case 206: return "Partial Content"
	case 300: return "Multiple Choices"
	case 301: return "Moved Permanently"
	case 302: return "Found"
	case 303: return "See Other"
	case 304: return "Not Modified"
	case 307: return "Temporary Redirect"
	case 308: return "Permanent Redirect"
	case 400: return "Bad Request"
	case 401: return "Unauthorized"
	case 402: return "Payment Required"
	case 403: return "Forbidden"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 406: return "Not Acceptable"
	case 407: return "Proxy Authentication Required"
	case 408: return "Request Timeout"
	case 409: return "Conflict"
	case 410: return "Gone"
	case 411: return "Length Required"
	case 412: return "Precondition Failed"
	case 413: return "Content Too Large"
	case 414: return "URI Too Long"
	case 415: return "Unsupported Media Type"
	case 416: return "Range Not Satisfiable"
	case 417: return "Expectation Failed"
	case 421: return "Misdirected Request"
	case 422: return "Unprocessable Content"
	case 423: return "Locked"
	case 424: return "Failed Dependency"
	case 425: return "Too Early"
	case 426: return "Upgrade Required"
	case 428: return "Precondition Required"
	case 429: return "Too Many Requests"
	case 431: return "Request Header Fields Too Large"
	case 451: return "Unavailable For Legal Reasons"
	case 500: return "Internal Server Error"
	case 501: return "Not Implemented"
	case 502: return "Bad Gateway"
	case 503: return "Service Unavailable"
	case 504: return "Gateway Timeout"
	case 505: return "HTTP Version Not Supported"
	case 507: return "Insufficient Storage"
	case 511: return "Network Authentication Required"
	}
	return ""
}

// date writes a time as HTTP wants it, such as Sun, 27 Dec 2026 07:20:00 GMT.
DATE :: 29
date :: proc(to: []u8, seconds: i64) {
	days, rest := seconds / 86400, seconds % 86400
	// The day of the month out of a number of days, by eras of 400 years that begin in March.
	z := days + 719468
	era := z / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + 3 if mp < 10 else mp - 9
	y := yoe + era * 400 + (1 if m <= 2 else 0)
	two :: proc(to: []u8, n: i64) { to[0], to[1] = u8('0' + n / 10), u8('0' + n % 10) }
	copy(to, "Thu, 00 Jan 0000 00:00:00 GMT")
	DAYS, MONTHS := "ThuFriSatSunMonTueWed", "JanFebMarAprMayJunJulAugSepOctNovDec"
	copy(to, DAYS[days % 7 * 3:][:3])
	two(to[5:], d)
	copy(to[8:], MONTHS[(m - 1) * 3:][:3])
	two(to[12:], y / 100); two(to[14:], y % 100)
	two(to[17:], rest / 3600); two(to[20:], rest / 60 % 60); two(to[23:], rest % 60)
}
