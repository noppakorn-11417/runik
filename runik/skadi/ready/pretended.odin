package skadi_ready

// With -define:SKADI_SIM=true the kernel is one that only pretends: ../sim/world/ready.odin.
PRETENDED :: #config(SKADI_SIM, false)

Kernel :: struct {
	watch:        proc(fd: i32),
	watch_writes: proc(fd: i32, watched: bool),
	unwatch:      proc(fd: i32, writes: bool),
	listen:       proc(fd: i32, has, want: [2]Mode, known: bool) -> int,
	forget:       proc(fd: i32, has: [2]Mode),
	is_ready:     proc(fd: i32, out: bool) -> bool,
	wait:         proc(e: ^Engine, at_most: i64),
	accept:       proc(fd: i32) -> int,
	recv:         proc(fd: i32, b: []u8, only_a_look: bool) -> int,
	unread:       proc(fd: i32) -> int,
	untaken:      proc(fd: i32) -> int,
	send:         proc(fd: i32, b: []u8) -> int,
	shutdown:     proc(fd: i32, both: bool) -> int,
	close:        proc(fd: i32) -> int,
	clock:        proc() -> i64,
}

when PRETENDED {

	kernel: Kernel

	@(private) poll_make        :: proc() -> i32 { return 0 }
	@(private) sys_watch        :: proc(_, fd: i32) { kernel.watch(fd) }
	@(private) sys_watch_writes :: proc(_, fd: i32, watched: bool) { kernel.watch_writes(fd, watched) }
	@(private) sys_unwatch      :: proc(_, fd: i32, writes: bool) { kernel.unwatch(fd, writes) }
	@(private) sys_listen       :: proc(_, fd: i32, has, want: [2]Mode, known: bool) -> int { return kernel.listen(fd, has, want, known) }
	@(private) sys_forget       :: proc(_, fd: i32, has: [2]Mode) { kernel.forget(fd, has) }
	@(private) sys_wait         :: proc(e: ^Engine, at_most: i64) { kernel.wait(e, at_most) }
	@(private) sys_accept       :: proc(fd: i32) -> int { return kernel.accept(fd) }
	@(private) sys_recv         :: proc(fd: i32, b: []u8) -> int { return kernel.recv(fd, b, false) }
	@(private) sys_peek         :: proc(fd: i32, b: []u8) -> int { return kernel.recv(fd, b, true) }
	@(private) sys_unread       :: proc(fd: i32) -> int { return kernel.unread(fd) }
	@(private) sys_untaken      :: proc(fd: i32) -> int { return kernel.untaken(fd) }
	@(private) sys_send         :: proc(fd: i32, b: []u8) -> int { return kernel.send(fd, b) }
	@(private) sys_shutdown     :: proc(fd: i32, both: bool) -> int { return kernel.shutdown(fd, both) }
	@(private) sys_close        :: proc(fd: i32) -> int { return kernel.close(fd) }
	@(private) forget_poll      :: proc(_: ^Engine) {}
	is_ready :: proc(fd: i32, out: bool) -> bool { return kernel.is_ready(fd, out) }
	clock :: proc() -> i64 { return kernel.clock() }

}
