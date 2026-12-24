#+build linux
package runik

import "core:strings"
import "core:sys/linux"

_ :: strings
_ :: linux

// On Linux the kernel tells about changes through inotify. It watches the folders, and tells about the files in
// them that were written, moved or removed.
when DEV {
	@(private)
	Watch :: struct {
		fd: linux.Fd,
	}

	@(private)
	watch_arm :: proc(w: ^Watch, dirs, files: []string) {
		w.fd, _ = linux.inotify_init1({.CLOEXEC})
		for dir in dirs {
			linux.inotify_add_watch(w.fd, strings.clone_to_cstring(dir, context.temp_allocator), {.CLOSE_WRITE, .MOVED_TO, .MOVED_FROM, .CREATE, .DELETE})
		}
	}

	@(private)
	watch_wait :: proc(w: ^Watch) {
		events: [4096]u8
		linux.read(w.fd, events[:])
	}

	@(private)
	watch_disarm :: proc(w: ^Watch) {
		linux.close(w.fd)
	}
}
