// package skadi_io is what a server and a kernel say to each other. A server gets completions and gives back requests, and never
// calls anything by itself. So the same server runs on io_uring, and in a simulation that only pretends to be one.
package skadi_io

Kind :: enum u8 {
	None,
	Give,       // a receive buffer is free again. This takes effect at once, before the requests that come after it
	Accept,     // connections: a completion for each, until one comes without More
	Recv,       // what a client sends, each time in the next free buffer, until a completion comes without More
	Send,       // as many of the bytes as there is room for. They have to stay where they are until the completion
	Unread,     // how many bytes have come that nobody has taken. What is taken later is reported later. Or that the client is gone,
	            // also when something of it still lies there. This may be said only once
	Untaken,    // how many bytes have been sent that the client has not taken yet
	Shutdown,   // nothing more will be sent. With `both` nothing more is received either, and that ends whatever still waits
	Cancel,     // ends the request `target`, or every request for the descriptor when there is no target. io_uring looks for it in
	            // a list that can be very long, so it is for what happens rarely
	Close,
	Bell,       // another thread has something for this one. Only ../engine hears it
	Stray,      // the close of a connection for which there was no room. Only the user data says so
	Wait,       // for a descriptor that is not a client's: something can be read, or with `out` written. The one who has asked does the
	            // reading. With `stays` it may be said each time that it is so, until a completion comes without More
	Unwait,     // ends the wait `target`. The completion of that one says so
	Leave,      // the descriptor belongs to somebody else from now on. Nothing is asked for it any more by then, and nothing is said of it here after that
}

// User comes back with every completion. The generation says which connection the slot had when the request was made.
User :: bit_field u64 {
	slot: u32  | 32,
	gen:  u32  | 24,
	kind: Kind | 8,
}

Op :: struct {
	kind:   Kind,
	buffer: u16,
	fd:     i32,
	user:   User,
	target: User,
	data:   []u8,
	now:    bool,      // a send that does not wait for room: without any it fails with AGAIN
	both:   bool,
	out:    bool,
	stays:  bool,
}

Flag  :: enum u8 { More, Buffer }
Flags :: bit_set[Flag; u8]

Completion :: struct {
	user:   User,
	res:    i32,
	flags:  Flags,
	buffer: u16,
	at:     u32,       // where in the buffer it begins. Several completions can share one, and each gives it back
}

// The numbers of Linux.
NOT_FOUND     :: -2
INTERRUPTED   :: -4
BAD           :: -9
AGAIN         :: -11
NO_MEMORY     :: -12
NO_FILES      :: -23    // in the whole system, and TOO_MANY in this process
TOO_MANY      :: -24
PIPE          :: -32
ABORTED       :: -103
RESET         :: -104
NO_BUFFERS    :: -105
NOT_CONNECTED :: -107
TIMED_OUT     :: -110
ALREADY       :: -114
CANCELED      :: -125

// is_the_end is for the error that a socket keeps until somebody asks for it. Only these three say that the connection is over. Linux keeps other
// things in the same place, such as a router that did not know the way for a moment, and after those it goes on.
is_the_end :: proc(e: i32) -> bool { return e == -RESET || e == -PIPE || e == -TIMED_OUT }
