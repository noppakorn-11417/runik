#+build darwin
package runik

import "core:strings"
import "core:sys/kqueue"
import "core:sys/posix"

_ :: strings
_ :: kqueue
_ :: posix

// On macOS the kernel tells about changes through kqueue, for each folder and file that is open.
when DEV {
	@(private)
	Watch :: struct {
		kq:  kqueue.KQ,
		fds: [dynamic]posix.FD,
	}

	// watch_arm opens the folders, for files that come and go, and the files, for what is written in them.
	@(private)
	watch_arm :: proc(w: ^Watch, dirs, files: []string) {
		if w.kq == 0 {
			w.kq, _ = kqueue.kqueue()
		}
		changes := make([dynamic]kqueue.KEvent, context.temp_allocator)
		for paths in ([][]string{dirs, files}) {
			for path in paths {
				fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC})
				if fd < 0 {
					continue
				}
				append(&w.fds, fd)
				event := kqueue.KEvent {
					ident  = uintptr(fd),
					filter = .VNode,
					flags  = {.Add, .Clear},
				}
				event.fflags.vnode = {.Write, .Extend, .Attrib, .Delete, .Rename, .Link}
				append(&changes, event)
			}
		}
		kqueue.kevent(w.kq, changes[:], nil, nil)
	}

	@(private)
	watch_wait :: proc(w: ^Watch) {
		events: [1]kqueue.KEvent
		kqueue.kevent(w.kq, nil, events[:], nil)
	}

	// A file that is closed takes its events out of the queue.
	@(private)
	watch_disarm :: proc(w: ^Watch) {
		for fd in w.fds {
			posix.close(fd)
		}
		clear(&w.fds)
	}
}
