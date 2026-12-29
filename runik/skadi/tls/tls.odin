// package skadi_tls is what a server wants from TLS, and nothing of how it is done. There are two that do it: `tls13`, which is our own, and
// `openssl`, which asks the library of that name. A program imports the one that it wants, and gives what its `server` makes to a door:
//
//	side, err := tls13.server({certificates = {{chain = #load("chain.pem"), key = #load("key.pem")}}})
//	skadi.serve({handler = answer, doors = {{port = 443, tls = side}}})
//
// Nothing here knows a socket. What came from the network goes into `step`, and what has to go there stands in `out`.
package skadi_tls

import "base:runtime"
import "core:os"
import "../buf"

// The simulation in ../sim is built with -define:SKADI_SIM=true. It puts in one mistake after the other, and has to find each of them. Without that
// `planted` is always false, and nothing of this is in the program.
PLANTED :: #config(SKADI_SIM, false)
when PLANTED {
	@(thread_local) bug: Bug
	@(thread_local) at_once: bool      // new keys go out as soon as somebody asks for them, as OpenSSL does it, and not with the next answer
	@(thread_local) copies: u8         // so often somebody has got the keys for tickets
}
planted :: #force_inline proc "contextless" (b: Bug) -> bool { when PLANTED { return bug == b } else { return false } }

Bug :: enum {
	None,
	// In shared.odin
	Old_Certificates,                 // nobody looks whether there are new ones
	Thrown_Away_In_Use,               // the old ones go at once, and another thread still has them
	Never_Thrown_Away,
	Own_Keys_For_Tickets,             // each thread has others, and none can open the tickets of another one
	Keys_Of_Tickets_Stay,             // so whoever steals them can open all tickets that there ever were
	Stolen_Keys_Stay_Good,            // there are new certificates, because somebody has stolen the old ones, and the keys of the tickets go on as they were
	Nobody_Looks_Without_Clients,     // a thread that nobody comes to keeps old certificates and old keys, for days
	// In ../tls13
	Same_Nonce,                       // of several records in a row only the last one is counted
	Keys_For_Ever,                    // one key seals more records than it may
	Owed_Keys_Forgotten,              // the other side has asked for new keys
	Secrets_Left_Behind,              // in memory that goes back
	Handshake_Kept,                   // it is through, and its secrets are still there
	Old_Ticket_Taken,
	Tickets_For_Ever,                 // each connection gives a new ticket, so whoever comes every day never has to see a certificate again
	Ticket_For_Any_Certificate,       // it was given under one that is not here any more
	Second_Hello_Not_Compared,        // we ask for another key, and somebody comes with another hello
	Ticket_Of_The_Last_Period_Refused,
	Nothing_For_Ever,                 // empty records and new keys, one after the other, as many as somebody likes
	Something_In_Between,             // half a message, then a record of another kind, and then the other half
	Any_Length,                       // of a message, as it says itself
	First_Certificate_For_All,
	Finished_Not_Looked_At,
	Record_Kept,                      // the memory for one that was not whole stays when it is
	Room_For_What_The_Head_Says,      // five bytes come, and 16 KB are taken for them
	Goodbye_In_Plain,                 // there are keys already
	What_Does_Not_Open_Is_Skipped,    // and the connection goes on
	Any_Protocol,                     // the client speaks only what we do not, and hears nothing about that
}

Event :: enum u8 {
	More,      // everything is used, and more has to come
	Next,      // it was not for the server. There may be more behind it
	Data,      // `text` is for the server. It is good until the next call on this thread. There may be more behind it
	Closed,    // the other side sends nothing more. It may still listen. This comes once, and what comes behind it is thrown away
	Failed,    // the same, and nothing more can be said either. `out` says why, for the other side
}

// Whoever reads a text may look so many bytes behind its end, whatever stands there, and whoever calls `step` promises the same for `data`.
SLACK :: 64

// Session is what the server sees of a connection. Each side has more behind it. The server reads all of it and changes only `out`, which it may
// empty, or take away and put another one there.
Session :: struct {
	side:     ^Side,
	out:      buf.Buf,       // from the memory that `accept` got
	protocol: string,        // what both want to speak (ALPN), one of those that `begin` got. Nothing when the client did not say
	open:     bool,          // the handshake is through
	silent:   bool,          // nothing more can be said: there was a goodbye, or an end
	partial:  bool,          // there is a record that is not whole
}

// Side is one of the two, with its certificates. Many threads have it at once.
Side :: struct {
	// Every thread begins and ends once. What it gets there belongs to it alone, and all its sessions come from that. `protocols` is not copied, so the
	// list has to stay until the end.
	begin:   proc(side: ^Side, protocols: []string, memory: runtime.Allocator) -> (here: rawptr, ok: bool),
	end:     proc(side: ^Side, here: rawptr),
	// `now` is in seconds, for tickets. It gives nothing when there is no memory.
	accept:  proc(side: ^Side, here: rawptr, memory: runtime.Allocator, now: i64) -> ^Session,
	// look takes what is new: certificates, and the keys for tickets. `accept` does that too, but nobody may come for days, and what is old should not
	// stay in memory for so long.
	look:    proc(side: ^Side, here: rawptr, now: i64),
	// step changes what is in `data`. It is called until it wants more, also when nothing is left.
	step:    proc(s: ^Session, data: []u8) -> (used: int, event: Event, text: []u8),
	// seal puts a text into `out`. It says false when that cannot be, and then the connection is of no use any more.
	seal:    proc(s: ^Session, text: []u8) -> bool,
	close:   proc(s: ^Session),       // says goodbye
	destroy: proc(s: ^Session),
	// New certificates, for whoever comes from now on. When they are not good, those that are there stay. It may be called from any thread.
	renew:   proc(side: ^Side, certificates: []Certificate) -> Error,
	free:    proc(side: ^Side),       // when no thread has it any more
}

// Config is what both sides take.
Config :: struct {
	certificates: []Certificate,     // the first one is for clients that name nobody, or somebody whom nobody here is
	// For so many seconds a client may come back with a ticket, and needs no new proof of who the server is. 0 means two hours, and more than a week counts
	// as a week, as TLS 1.3 says. With every ticket it gets another one, and that also ends a week after it has seen a certificate. A ticket is good as
	// long as that certificate is here. Less than 0 means that there are no tickets.
	tickets:      i64,
	// The keys of the tickets come from here. Servers that have the same one take each other's tickets, also after a restart. Nothing means that
	// this one takes a random one of its own, and another one whenever `renew` brings another certificate. Whoever gives a seed has to change it
	// himself when somebody may have stolen it.
	seed:         [32]u8,
}
TWO_HOURS, WEEK :: 7200, 604_800

// Certificate is a chain, with the one of the server first, and the key that belongs to it. Both are texts in PEM. Nobody has to keep them.
Certificate :: struct { chain, key: []u8 }

Error :: enum u8 {
	None,
	No_Certificate,       // there has to be one
	Cannot_Read,          // a file is not there, or may not be read
	Bad_Certificate,      // it is no certificate, or one that clients refuse. /usr/bin/openssl of macOS makes such ones, see README.md
	Bad_Key,
	Key_Does_Not_Fit,     // it belongs to another certificate
	No_Library,           // OpenSSL is not there, or is older than 3.0
	No_Memory,
}

// read_certificate reads the two files. `delete_certificate` gives the memory back.
read_certificate :: proc(chain, key: string, allocator := context.allocator) -> (c: Certificate, err: Error) {
	bad: os.Error
	c.chain, bad = os.read_entire_file(chain, allocator)
	if bad == nil { c.key, bad = os.read_entire_file(key, allocator) }
	if bad != nil { delete_certificate(c, allocator); return {}, .Cannot_Read }
	return c, .None
}

delete_certificate :: proc(c: Certificate, allocator := context.allocator) {
	if len(c.key) > 0 { wipe(raw_data(c.key), len(c.key)) }
	delete(c.chain, allocator)
	delete(c.key, allocator)
}

// fits says whether a name in a certificate is good for the name that a client wants. A star stands for the first part of a name and for nothing
// else. Capital letters do not count.
fits :: proc "contextless" (pattern, name: string) -> bool {
	same :: proc "contextless" (a, b: string) -> bool {
		if len(a) != len(b) { return false }
		for i in 0 ..< len(a) { if small(a[i]) != small(b[i]) { return false } }
		return true
	}
	small :: proc "contextless" (c: u8) -> u8 { return c | 0x20 if c >= 'A' && c <= 'Z' else c }
	if len(pattern) > 2 && pattern[0] == '*' && pattern[1] == '.' {
		dot := 0
		for dot < len(name) && name[dot] != '.' { dot += 1 }
		return dot > 0 && same(pattern[1:], name[dot:])
	}
	return len(name) > 0 && same(pattern, name)
}
