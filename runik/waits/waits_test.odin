package waits

import "core:nbio"
import "core:net"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../skadi/loop"

// Whoever waits hears the same from both loops: that something came, or that it is late, once, and nothing when he has given up.
@(test)
both_loops_say_the_same :: proc(t: ^testing.T) {
	Listener :: struct {
		waits:  Wait,
		heard:  int,
		late:   int,
		socket: net.TCP_Socket,
	}
	hears :: proc(who: ^Listener, is_late: bool) {
		who.waits = {}
		who.heard += 1
		who.late += int(is_late)
	}
	@(static) looked_after: int
	for has_skadi in ([]bool{true, false}) {
		l: loop.Loop
		looked_after = 0
		if has_skadi {
			testing.expect(t, loop.start(&l, by_ready = true, dense = false))
			use_loop(&l, proc() {looked_after += 1})
		} else {
			testing.expect_value(t, nbio.acquire_thread_event_loop(), nil)
		}
		tick :: proc(l: ^loop.Loop, times: int) {
			for _ in 0 ..< times {
				if here.loop != nil {
					loop.tick(l, 20 * time.Millisecond)
				} else {
					nbio.tick(20 * time.Millisecond)
				}
			}
		}
		pair: [2]posix.FD
		testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &pair) == .OK)
		one := Listener{socket = net.TCP_Socket(pair[0])}
		other := posix.FD(pair[1])
		say := [1]u8{'a'}

		one.waits = for_socket(one.socket, .In, &one, hears, limit = time.Millisecond)
		testing.expect(t, one.waits != {})
		tick(&l, 3)
		testing.expect(t, one.heard == 1 && one.late == 1 && one.waits == {}, "nothing came, and nobody has said so")

		one.waits = for_socket(one.socket, .In, &one, hears)
		posix.write(other, raw_data(say[:]), 1)
		tick(&l, 3)
		testing.expect(t, one.heard == 2 && one.late == 1, "something came, and nobody has said so")

		// It is still there. But who has given up does not hear of it, and may wait again.
		one.waits = for_socket(one.socket, .In, &one, hears)
		give_up(&one.waits)
		testing.expect(t, one.waits == {})
		tick(&l, 2)
		testing.expect(t, one.heard == 2, "who has given up is called")
		one.waits = for_socket(one.socket, .In, &one, hears)
		writes := Listener{socket = one.socket}
		writes.waits = for_socket(one.socket, .Out, &writes, hears)
		tick(&l, 3)
		testing.expect(t, one.heard == 3 && writes.heard == 1, "one waits to read and one to write, and one of them was forgotten")

		before := round()
		tick(&l, 1)
		if has_skadi {
			testing.expect(t, round() != before)
			testing.expect_value(t, looked_after, 4)
			loop.close(&l)
			loop.leave(&l)
			loop.destroy(&l)
			use_loop(nil)
		} else {
			nbio.release_thread_event_loop()
		}
		posix.close(pair[0])
		posix.close(pair[1])
	}
}
