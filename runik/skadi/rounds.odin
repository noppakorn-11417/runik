package skadi

import "core:sync"
import crew "crew"
import loop "loop"

// The threads of a server go round: they sleep until something happens, and call whoever wanted to know. A program can ask to be called too.
// So a handler that needs something from a database sends its question, takes a ticket with `later`, and waits for the descriptor of that
// connection on the same thread. Nobody blocks, and nothing goes from one thread to another.
//
//	l := skadi.here()
//	skadi.wait_for(l, line.socket, .In, line, proc(line: ^Line, e: skadi.Event) { ... }, limit = 5 * time.Second)
//
// See loop/loop.odin and loop/calls.odin for what each of these promises. In short: whoever is called gets nothing, one value of at most 16
// bytes, or two of at most 8, and after `take_back` he is never called. What a call takes from `context.temp_allocator` is gone after the
// round. A call may not wait for anything, like a handler.
Loop  :: loop.Loop
Ref   :: loop.Ref
Way   :: loop.Way          // .In to read, and .Out to write
Event :: loop.Event        // .Ready, .Late or .Failed

here      :: loop.here
next      :: loop.next
after     :: loop.after
wait_for  :: loop.wait_for
watch     :: loop.watch
take_back :: loop.take_back
is_there  :: loop.is_there
tell      :: loop.tell     // the only one for other threads
hold      :: loop.hold
let_go    :: loop.let_go

// have_besides says how many connections the program has on this thread itself, such as those that it got through `leaves`. Whoever comes goes to
// the thread that has the fewest in all.
have_besides :: proc(l: ^Loop, count: int) {
	if m := (^crew.Member)(l.guest.data); m != nil { sync.atomic_store_explicit(&m.others, count, .Relaxed) }
}

// A thread without a server can have a loop as well: begin_loop makes it, each `tick` is one round, and end_loop ends it.
begin_loop :: loop.begin
end_loop   :: loop.end
tick       :: loop.tick
