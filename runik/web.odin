#+build !freestanding
package runik

import "base:runtime"
import "core:fmt"
import "core:hash"
import http "core:http/server"
import "core:net"
import "core:slice"
import "core:strings"

// The folder web of an app has what a browser takes as it is: pages, styles, scripts, pictures and fonts. Its
// files are inside the program, so that there is one file to deploy. The ETag of a file is the hash of what is
// in it, and a browser that has the file already hears 304 Not Modified and gets nothing again.
//
// A file answers a GET or a HEAD that no operation takes, and an app where an operation and a file have the
// same path does not open. index.html of a folder is also at the path of the folder: web/index.html at /. Only a
// file that is there can be asked for, because a path is looked up and never put together.
@(private)
Web_File :: struct {
	path: string, // as a browser asks for it: "/css/site.css"
	data: []byte,
	etag: string,
}

// web takes the files of one folder below web of the app, which #load_directory put inside the program. The
// generated contract calls it for every folder that has files.
web :: proc(app: ^App, folder: string, files: []runtime.Load_Directory_File, loc := #caller_location) {
	files := files
	when DEV {
		files = read_folder(loc, folder)
	}
	below := strings.trim_prefix(strings.trim_prefix(folder, "web"), "/")
	for file in files {
		if strings.has_prefix(file.name, ".") {
			continue // such as .DS_Store
		}
		f := new(Web_File)
		f^ = {
			path = fmt.aprintf("/%s%s%s", below, "/" if below != "" else "", file.name),
			data = file.data,
			etag = fmt.aprintf(`"%016x"`, hash.fnv64a(file.data)),
		}
		app.web[f.path] = f
		if file.name == "index.html" {
			app.web[f.path[:len(f.path) - len(file.name)]] = f
		}
	}
}

// web_in_the_way finds a file of web that an operation would take the place of.
@(private)
web_in_the_way :: proc(app: ^App) -> (problem: string) {
	paths, _ := slice.map_keys(app.web, context.temp_allocator)
	slice.sort(paths)
	for path in paths {
		for &r in app.routes {
			if fits, _ := match(slice.from_ptr(&r, 1), r.method, path); fits != nil {
				return fmt.aprintf("web%s:1: %s has the same path as this file, so one of the two has to move", app.web[path].path, r.pattern)
			}
		}
	}
	return ""
}

// answer_with_file answers with the file of web that a GET or a HEAD asks for, and says whether there is one.
@(private)
answer_with_file :: proc(app: ^App, ctx: ^http.Ctx) -> bool {
	if ctx.req.line.method != .Get && ctx.req.line.method != .Head {
		return false
	}
	path, _, _ := strings.partition(ctx.req.line.target, "?")
	decoded, ok := net.percent_decode(path, context.temp_allocator)
	file := app.web[decoded] if ok else nil
	if file == nil {
		return false
	}
	data := file.data
	when DEV {
		// The answer goes out after the app may have taken over another version of the file.
		data = slice.clone(data, context.temp_allocator)
	}
	http.set_header(ctx, .ETag, file.etag)
	// A browser asks again every time, and mostly hears 304.
	http.set_header(ctx, .Cache_Control, "no-cache")
	http.respond_file_content(ctx, file.path, data)
	return true
}

@(private)
close_web :: proc(app: ^App) {
	// The path of a folder is a part of the path of its index.html, so nothing is freed before all are found.
	files := make([dynamic]^Web_File, 0, len(app.web), context.temp_allocator)
	for path, file in app.web {
		if path == file.path {
			append(&files, file)
		}
	}
	for file in files {
		delete(file.path)
		delete(file.etag)
		free(file)
	}
	delete(app.web)
}
