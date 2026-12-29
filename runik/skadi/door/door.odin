// package skadi_door lets people in at one port. Like ../core it never calls the kernel: it says what it wants, and hears what came of it.
//
// One request is enough for as many as come. But it may end at any time, and it fails when the process has no descriptor left or the system no
// memory. Then the next one would fail as well, at once, for ever. So the pause before it grows, and whoever leaves is a reason to try
// again.
package skadi_door

import io "../io"

NEVER :: max(i64)
AGAIN :: 1000           // so long it waits before it asks a second time to cancel

Bug :: enum {
	None,
	Accept_Not_Armed_Again,
	Accept_Dead_After_Too_Many,       // no descriptor was free
	Accept_Canceled_Once,             // the server ends, but the cancel of the accept came too late
	Accept_Canceled_Without_A_Pause,  // what has not even begun cannot be canceled, and it is asked for again and again
	Accept_Goes_Round,                // the system has no files or no memory, and the accept is armed again at once, for ever
	Door_Stays_Closed,                // no descriptor was free, then one is, and the pause goes on
}
PLANTED :: #config(SKADI_SIM, false)
planted :: #force_inline proc "contextless" (d: ^Door, bug: Bug) -> bool { when PLANTED { return d.bug == bug } else { return false } }

Door :: struct {
	listener:  i32,
	number:    u32,
	accepting: bool,        // the kernel has the request
	accept_at: i64,         // not before that it is made again
	refused:   uint,        // so many in a row have failed
	asked_at:  i64,         // when it was made, and when somebody has left last
	left_at:   i64,
	stopping:  bool,
	locking:   bool,        // it is being canceled
	again:     i64,         // from when on that may be asked for once more
	bug:       Bug,
}

// FIRST is the slot of what is for a door and not for a connection. The one with number n has FIRST - n.
FIRST :: max(u32)
MOST  :: 1 << 16

is_for_a_door :: #force_inline proc "contextless" (user: io.User) -> bool { return user.slot > FIRST - MOST }
door_of       :: #force_inline proc "contextless" (user: io.User) -> int { return int(FIRST - user.slot) }

// want puts what it wants from the kernel now behind the others.
want :: proc(d: ^Door, now: i64, ops: ^[dynamic]io.Op) {
	// A cancel can come too late, and then the accept goes on. So this asks until it has ended.
	if d.stopping && d.accepting && !d.locking && now >= d.again {
		append(ops, io.Op{kind = .Cancel, fd = d.listener, user = {kind = .Cancel, slot = FIRST - d.number}, target = {kind = .Accept, slot = FIRST - d.number}})
		d.locking = true
		if !planted(d, .Accept_Canceled_Without_A_Pause) { d.again = now + AGAIN }
	}
	if !d.accepting && !d.stopping && now >= d.accept_at {
		append(ops, io.Op{kind = .Accept, fd = d.listener, user = {kind = .Accept, slot = FIRST - d.number}})
		d.accepting, d.asked_at = true, now
	}
}

// heard takes what the kernel says to this door, and gives who has come in, or -1.
heard :: proc(d: ^Door, now: i64, c: io.Completion) -> (fd: i32) {
	if c.user.kind == .Cancel { d.locking = planted(d, .Accept_Canceled_Once); return -1 }
	if .More not_in c.flags { d.accepting = planted(d, .Accept_Not_Armed_Again) && c.res >= 0 }
	if c.res >= 0 { d.refused = 0; return c.res }
	// Either this one client was gone, and the next one can come. Or there is no descriptor or no memory, and then the pause grows, from
	// nothing to 50 ms. Whoever has left since it was armed has made room, and that is a reason to try again, once.
	room := d.left_at >= d.asked_at && !planted(d, .Door_Stays_Closed)
	d.left_at = -1
	d.accept_at = now + (min(1000 << (d.refused - 1), 50_000) if d.refused > 0 && !room && !planted(d, .Accept_Goes_Round) else 0)
	d.refused = min(d.refused + 1, 7)
	if planted(d, .Accept_Dead_After_Too_Many) && c.res == io.TOO_MANY { d.accept_at = NEVER }
	return -1
}

// left: somebody is gone, and there is a descriptor again.
left :: proc(d: ^Door, now: i64) {
	d.left_at = now
	if !planted(d, .Door_Stays_Closed) && d.accept_at != NEVER { d.accept_at = 0 }
}

// stop closes it. Whoever is still let in after that has come too late.
stop :: proc(d: ^Door) { d.stopping = true }

is_closed :: proc(d: ^Door) -> bool { return d.stopping && !d.accepting }

next_time :: proc(d: ^Door) -> i64 {
	if !d.accepting && !d.stopping { return d.accept_at }
	if d.accepting && d.stopping && !d.locking { return d.again }
	return NEVER
}
