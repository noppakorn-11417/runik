#+build !freestanding
package runik

import "base:runtime"
import "core:crypto"
import "core:crypto/siphash"
import "core:sync"
import "core:time"

// How often somebody may ask an operation with @atMost(10, "1m", "email"): ten times in a minute with the same email. A
// handler could not count that, because a failure undoes everything that it wrote. So the app counts, in its memory, and
// before a turn begins. Each server counts for itself.
//
// An operation has so many counters and never more, whatever it is asked. Which one a value gets comes from SipHash with
// a key that nobody knows, so nobody can look for values that share one. Two that do count as one, which only makes the
// limit stricter.
//
// A counter is when its time began, in milliseconds since the app opened, and how many came since then. The time begins
// with the first request, and with the first after it is over.
@(private)
COUNTERS :: 1 << 16
@(private = "file")
COUNT_BITS :: 24
@(private)
MOST_TIMES :: 1_000_000

@(private)
Limit :: struct {
	times:    int, // 0 for an operation without one
	window:   time.Duration,
	at:       uintptr, // of the field in the input
	type:     ^runtime.Type_Info,
	key:      [siphash.KEY_SIZE]byte,
	counters: []u64,
}

@(private)
add_limit :: proc(app: ^App, r: ^Route) {
	said := r.at_most
	if said == {} {
		return
	}
	window, is_time := read_duration(said.window)
	at, type := uintptr(0), (^runtime.Type_Info)(nil)
	if fields, is_struct := runtime.type_info_base(request_type(r)).variant.(^runtime.Type_Info_Struct); is_struct {
		if i := field_named(fields, said.field); i >= 0 {
			at, type = fields.offsets[i], fields.types[i]
		}
	}
	is_one_value := false
	if type != nil {
		#partial switch _ in runtime.type_info_base(type).variant {
		case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
			is_one_value = true
		}
	}
	switch {
	case r.is_step:
		complain(app, r.loc, "%s: nobody asks a step, so it cannot say how often", r.pattern)
	case said.times < 1 || said.times > MOST_TIMES || !is_time:
		complain(app, r.loc, `%s: how often somebody may ask looks like {{10, "1m", "email"}}, and not like {{%d, %q, %q}}`, r.pattern, said.times, said.window, said.field)
	case !is_one_value:
		complain(app, r.loc, "%s: it counts requests with the same %s, and its input has no such field, or one that may be missing or holds more than one value", r.pattern, said.field)
	}
	if app.problem != "" {
		return
	}
	r.limit = {
		times    = said.times,
		window   = time.Duration(window) * time.Microsecond,
		at       = at,
		type     = type,
		counters = make([]u64, COUNTERS),
	}
	crypto.rand_bytes(r.limit.key[:])
}

// one_too_many counts a request, and says in how many seconds its client may come back when it was one too many.
@(private)
one_too_many :: proc(l: ^Limit, input: rawptr, now: time.Duration) -> (seconds: int, is_over: bool) {
	value := rawptr(uintptr(input) + l.at)
	ctx: siphash.Context
	siphash.init(&ctx, l.key[:], 2, 4)
	if _, is_text := runtime.type_info_base(l.type).variant.(^runtime.Type_Info_String); is_text {
		// Somebody who writes ANN and somebody who writes ann mean the same address.
		small: [256]byte
		for rest := (^string)(value)^; rest != ""; {
			n := min(len(rest), len(small))
			for i in 0 ..< n {
				c := rest[i]
				small[i] = c + 'a' - 'A' if c >= 'A' && c <= 'Z' else c
			}
			siphash.update(&ctx, small[:n])
			rest = rest[n:]
		}
	} else {
		siphash.update(&ctx, ([^]byte)(value)[:l.type.size])
	}
	sum: u64
	siphash.final(&ctx, &sum)

	counter := &l.counters[sum % COUNTERS]
	tick := u64(now / time.Millisecond) + 1 // so a counter that is 0 has not begun
	window := u64(l.window / time.Millisecond)
	was := sync.atomic_load_explicit(counter, .Relaxed)
	for {
		began, count := was >> COUNT_BITS, was & (1 << COUNT_BITS - 1)
		if began == 0 || tick >= began + window {
			began, count = tick, 0
		}
		if count >= u64(l.times) {
			return int((began + window - tick + 999) / 1000), true
		}
		is_mine: bool
		if was, is_mine = sync.atomic_compare_exchange_weak_explicit(counter, was, began << COUNT_BITS | (count + 1), .Relaxed, .Relaxed); is_mine {
			return 0, false
		}
	}
}
