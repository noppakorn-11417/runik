#+build !freestanding
package runik

import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:time/datetime"

// Time in JSON is RFC 3339 text. core:time reads exactly two digits of a fraction and drops the rest, so
// the reading is done here. Microseconds are what a database keeps, and what every client can send.

@(private = "file")
SECOND :: 1_000_000
@(private = "file")
DAY :: 24 * 60 * 60 * SECOND
@(private = "file")
TIME_FORM :: "not a time such as 2026-12-23T09:00:00Z, with at most 6 digits after the second"

// serve reads two clocks for every request. time.now and time.tick_now make a call to the kernel for that on Linux,
// and the C library reads the same clocks without one.
@(private)
time_now :: proc() -> Time {
	return Time(read_clock(.REALTIME) / 1000)
}

@(private)
tick_now :: proc() -> time.Tick {
	when ODIN_OS == .Linux {
		return {read_clock(posix.Clock(4))} // CLOCK_MONOTONIC_RAW, as time.tick_now
	} else {
		return time.tick_now()
	}
}

@(private = "file")
read_clock :: proc(clock: posix.Clock) -> (nanoseconds: i64) {
	at: posix.timespec
	posix.clock_gettime(clock, &at)
	return i64(at.tv_sec) * 1e9 + i64(at.tv_nsec)
}

// time_text writes at least milliseconds. It fails for a year that RFC 3339 cannot write.
@(private)
time_text :: proc(t: Time) -> (text: string, ok: bool) {
	b := strings.builder_make(0, 27)
	ok = write_time(&b, t)
	return strings.to_string(b), ok
}

// write_time is time_text without fmt, which takes longer than all the rest. serve writes a time for every
// request.
@(private)
write_time :: proc(b: ^strings.Builder, t: Time) -> bool {
	days, rest := i64(t) / DAY, i64(t) % DAY
	if rest < 0 {
		days, rest = days - 1, rest + DAY
	}
	date, err := datetime.ordinal_to_date(datetime.Ordinal(days) + unix_epoch())
	if err != .None || date.year < 1 || date.year > 9999 {
		return false
	}
	seconds, micros := rest / SECOND, rest % SECOND
	parts := [?]struct {
		value: i64,
		width: int,
		after: byte,
	}{{date.year, 4, '-'}, {i64(date.month), 2, '-'}, {i64(date.day), 2, 'T'}, {seconds / 3600, 2, ':'}, {seconds / 60 % 60, 2, ':'}, {seconds % 60, 2, '.'}}
	for part in parts {
		write_digits(b, part.value, part.width)
		strings.write_byte(b, part.after)
	}
	if micros % 1000 == 0 {
		write_digits(b, micros / 1000, 3)
	} else {
		write_digits(b, micros, 6)
	}
	strings.write_byte(b, 'Z')
	return true
}

// write_digits writes a number that is not negative with zeros in front, as in 007.
@(private)
write_digits :: proc(b: ^strings.Builder, value: i64, width: int) {
	digits: [20]byte
	v := value
	for i := width - 1; i >= 0; i -= 1 {
		digits[i] = '0' + byte(v % 10)
		v /= 10
	}
	strings.write_bytes(b, digits[:width])
}

@(private)
read_time :: proc(text: string) -> (t: Time, problem: string) {
	digits :: proc(text: string, at, count: int) -> (value: i64, ok: bool) {
		if at + count > len(text) {
			return
		}
		for c in transmute([]byte)text[at:at + count] {
			if c < '0' || c > '9' {
				return
			}
		}
		return strconv.parse_i64_of_base(text[at:at + count], 10)
	}
	parts: [6]i64
	starts := [6]int{0, 5, 8, 11, 14, 17}
	for start, i in starts {
		ok: bool
		if parts[i], ok = digits(text, start, 4 if i == 0 else 2); !ok {
			return 0, TIME_FORM
		}
	}
	if len(text) < 20 || text[4] != '-' || text[7] != '-' || (text[10] != 'T' && text[10] != 't') || text[13] != ':' || text[16] != ':' {
		return 0, TIME_FORM
	}
	day, err := datetime.components_to_ordinal(parts[0], parts[1], parts[2])
	if err != .None || parts[3] > 23 || parts[4] > 59 || parts[5] > 59 {
		return 0, "no such time"
	}

	end := 19
	micros, unit := i64(0), i64(SECOND)
	if text[end] == '.' {
		end += 1
		for ; end < len(text) && text[end] >= '0' && text[end] <= '9'; end += 1 {
			unit /= 10
			if unit == 0 && text[end] != '0' {
				return 0, TIME_FORM
			}
			micros += i64(text[end] - '0') * unit
		}
		if end == 20 {
			return 0, TIME_FORM
		}
	}
	offset: i64
	switch zone := text[end:]; {
	case zone == "Z" || zone == "z":
	case len(zone) == 6 && (zone[0] == '+' || zone[0] == '-') && zone[3] == ':':
		hours, hours_ok := digits(zone, 1, 2)
		minutes, minutes_ok := digits(zone, 4, 2)
		if !hours_ok || !minutes_ok || hours > 23 || minutes > 59 {
			return 0, TIME_FORM
		}
		offset = (hours * 60 + minutes) * (60 if zone[0] == '+' else -60)
	case:
		return 0, TIME_FORM
	}

	seconds := parts[3] * 3600 + parts[4] * 60 + parts[5] - offset
	t = Time(i64(day - unix_epoch()) * DAY + seconds * SECOND + micros)
	if _, ok := time_text(t); !ok {
		return 0, "no such time"
	}
	return t, ""
}

@(private = "file", rodata)
MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
@(private = "file", rodata)
WEEKDAYS := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}

// http_date writes a time as a header has it, as in Sat, 26 Dec 2026 16:23:41 GMT. core:time ends in the year 2262, and people
// write the end of 9999 for "never".
@(private)
http_date :: proc(t: Time) -> (text: string, ok: bool) {
	days, rest := i64(t) / DAY, i64(t) % DAY
	if rest < 0 {
		days, rest = days - 1, rest + DAY
	}
	day := datetime.Ordinal(days) + unix_epoch()
	date, err := datetime.ordinal_to_date(day)
	if err != .None || date.year < 1 || date.year > 9999 {
		return
	}
	seconds := rest / SECOND
	b := strings.builder_make(0, 29)
	strings.write_string(&b, WEEKDAYS[int(datetime.day_of_week(day))])
	strings.write_string(&b, ", ")
	write_digits(&b, i64(date.day), 2)
	strings.write_byte(&b, ' ')
	strings.write_string(&b, MONTHS[date.month - 1])
	strings.write_byte(&b, ' ')
	write_digits(&b, date.year, 4)
	for value, i in ([3]i64{seconds / 3600, seconds / 60 % 60, seconds % 60}) {
		strings.write_byte(&b, ' ' if i == 0 else ':')
		write_digits(&b, value, 2)
	}
	strings.write_string(&b, " GMT")
	return strings.to_string(b), true
}

@(private)
read_http_date :: proc(text: string) -> (t: Time, ok: bool) {
	if len(text) != len("Sat, 26 Dec 2026 16:23:41 GMT") || text[3:5] != ", " || text[16] != ' ' || text[25:] != " GMT" {
		return
	}
	month, is_month := slice.linear_search(MONTHS[:], text[8:11])
	if !is_month || !slice.contains(WEEKDAYS[:], text[:3]) || text[7] != text[11] || text[7] != ' ' && text[7] != '-' {
		return
	}
	b := strings.builder_make(0, 20)
	strings.write_string(&b, text[12:16])
	strings.write_byte(&b, '-')
	write_digits(&b, i64(month + 1), 2)
	strings.write_byte(&b, '-')
	strings.write_string(&b, text[5:7])
	strings.write_byte(&b, 'T')
	strings.write_string(&b, text[17:25])
	strings.write_byte(&b, 'Z')
	problem: string
	t, problem = read_time(strings.to_string(b))
	return t, problem == ""
}

@(private = "file")
unix_epoch :: proc() -> datetime.Ordinal {
	day, _ := datetime.components_to_ordinal(1970, 1, 1)
	return day
}
