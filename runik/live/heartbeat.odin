package live

import "../http"
import "core:nbio"
import "core:time"

// Sometimes nobody says that a client is gone: its network went away, or the kernel lost the news. So the heartbeat
// gets to everybody once in a period. Who was silent for half of it gets a ping, and who is still silent by the next time
// is closed. Somebody for whom something waits is not read, maybe, so there it counts how much of that they have taken.
//
// Everybody at once would hold up all others: 20,000 pings took 0.17 s in a trial. So the heartbeat goes through a
// hundredth of the places at a time. Without connections it does not beat.

@(private)
SLICES :: 100

@(private)
start_heartbeat :: proc(period: time.Duration) {
	w := &worker
	if w.beat != nil {
		return
	}
	w.period = period
	w.beat = nbio.timeout(period / SLICES, proc(_: ^nbio.Operation) {
		w := &worker
		w.beat = nil
		w.slice += 1
		for to := len(w.places) * PLACES * w.slice / SLICES; w.visited < to; w.visited += 1 {
			if c := &w.places[w.visited / PLACES][w.visited % PLACES]; .Used in c.flags {
				visit(c)
			}
		}
		if w.slice == SLICES {
			w.slice, w.visited = 0, 0
		}
		if w.open > 0 {
			start_heartbeat(w.period)
		}
	})
}

@(private)
visit :: proc(c: ^Connection) {
	if c.flags & {.Opening, .Busy, .Gone, .Over} != {} {
		return // these have a time of their own
	}
	has_to_take := c.writing != {}
	is_alive := time.Duration(now() - c.heard) < worker.period / 2
	confirmed := 0
	if has_to_take {
		taken := int(c.taken)
		// Linux says that there is room only when a third of its buffer is free. A slow line may need longer for that than a
		// period, and so what the client has confirmed meanwhile counts as well.
		if confirmed = http.confirmed_by_client(c.socket); c.confirmed > 0 {
			taken = max(taken, confirmed - c.confirmed)
		}
		is_alive = time.Duration(taken) * time.Second / TAKES_A_SECOND >= worker.period
	}
	c.taken, c.confirmed = 0, confirmed
	switch {
	case is_alive:
		c.flags -= {.Asked, .Slow}
	case .Asked in c.flags, .Slow in c.flags && has_to_take:
		if c.code == 0 {
			c.code = TOO_SLOW // for the log. The client hears nothing any more
		}
		close(c)
	case has_to_take:
		c.flags += {.Slow} // a ping would only stand behind what it does not take
	case:
		c.flags += {.Asked}
		c.flags -= {.Slow}
		put(c, .Ping, nil)
		flush(c)
	}
}

// let_go_of_the_heaviest ends the connections of this thread for which the kernel has more than their share, when it has too much
// for all of them. A client that sends and never reads is not read any more at some point, and then the kernel goes on taking what
// it sends. The server calls this.
let_go_of_the_heaviest :: proc(share: int) {
	for places in worker.places {
		for &c in places {
			if .Used in c.flags && c.flags & {.Opening, .Gone, .Over} == {} && http.kept_by_kernel_for(c.socket) > share {
				if c.code == 0 {
					c.code = NO_ROOM
				}
				http.let_go(c.socket)
				close(&c)
			}
		}
	}
}
