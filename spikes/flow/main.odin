// A throwaway experiment for the riskiest question of the plan: does a flow that has to wait for the
// outside world fit handlers that only have a signature? The framework is used as it is.
//
//	./spikes/flow/run
//
// It does. The question is a row (an Ask) that the first turn puts, and the answer is a request of its
// own. The driver below is what the framework would own; it only uses the public seam, vow.call.
//
// What to decide before building it for real:
//   - A refusal drops every effect, so the second turn cannot answer 404 and close its Ask. Either
//     the framework closes the Ask itself, or such a turn answers with data, as here.
//   - After a crash an Ask is sent again, so the outside must tolerate the same question twice.
//   - Whether the client waits can be read from the signature: no response in the first turn means wait.
package main

import "../../vow"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "summary"

JOURNAL :: "build/flow.journal"

outside_calls: int

// outside stands for a slow external API.
outside :: proc(text: string) -> string {
	sync.atomic_add(&outside_calls, 1)
	time.sleep(200 * time.Millisecond)
	return fmt.aprintf("summary of %s", text)
}

// drive answers one client. When a turn leaves an Ask and no response, it goes outside, hands the
// answer to the next turn, and the client gets the response of that turn.
drive :: proc(app: ^vow.App, method, target, body: string) -> vow.Outcome {
	out, _ := vow.call(app, method, target, body)
	for effect in out.effects {
		if strings.has_prefix(effect, "put Ask ") && out.response == "" {
			ask: summary.Ask
			json.unmarshal_string(effect[len("put Ask "):], &ask)
			return answer(app, ask)
		}
	}
	return out
}

answer :: proc(app: ^vow.App, ask: summary.Ask) -> vow.Outcome {
	text := outside(ask.text) // between two turns, so no lock is held
	body, _ := json.marshal(struct {text: string}{text}) // the path has the id
	// core:http/server has no method THEN, so a client cannot send this request.
	out, _ := vow.call(app, "THEN", fmt.aprintf("/asks/%d", u64(ask.id)), string(body))
	return out
}

// resume finishes the questions a crash left open.
resume :: proc(app: ^vow.App) -> int {
	out, _ := vow.call(app, "GET", "/asks", "")
	asks: []summary.Ask
	json.unmarshal_string(out.response, &asks)
	for ask in asks {
		answer(app, ask)
	}
	return len(asks)
}

main :: proc() {
	routes := []vow.Route {
		vow.route("POST /notes", summary.create_note),
		vow.route("GET /notes", summary.list_notes),
		vow.route("DELETE /notes/:id", summary.delete_note),
		vow.route("POST /notes/:id/summary", summary.ask_summary),
		vow.route("GET /asks", summary.list_asks),
		vow.route("THEN /asks/:id", summary.save_summary),
	}
	if len(os.args) > 1 {
		vow.run(..routes)
	}

	os.remove(JOURNAL)
	app: vow.App
	expect("open", vow.open(&app, routes, JOURNAL), "")
	drive(&app, "POST", "/notes", `{"body":"one"}`)
	drive(&app, "POST", "/notes", `{"body":"two"}`)
	drive(&app, "POST", "/notes", `{"body":"three"}`)

	// 1. The client waits. Meanwhile other requests go through.
	waiting := thread.create_and_start_with_poly_data(&app, proc(app: ^vow.App) {
		out := drive(app, "POST", "/notes/1/summary", "")
		expect("the waiting client gets the last response", out.response, `{"saved":true,"note":{"id":1,"body":"one","summary":"summary of one"}}`)
	})
	time.sleep(50 * time.Millisecond)
	slowest: time.Duration
	for _ in 0 ..< 100 {
		start := time.tick_now()
		drive(&app, "GET", "/notes", "")
		slowest = max(slowest, time.tick_since(start))
		time.sleep(time.Millisecond)
	}
	expect("nobody else waits for the outside", slowest < 20 * time.Millisecond, true)
	thread.join(waiting)

	// 2. The note goes away between the two turns.
	waiting = thread.create_and_start_with_poly_data(&app, proc(app: ^vow.App) {
		out := drive(app, "POST", "/notes/2/summary", "")
		expect("a late answer is not saved", out.response, `{"saved":false,"note":{"id":0,"body":"","summary":""}}`)
	})
	time.sleep(50 * time.Millisecond)
	drive(&app, "DELETE", "/notes/2", "")
	thread.join(waiting)
	expect("a deleted note stays deleted", drive(&app, "GET", "/notes", "").response, `[{"id":1,"body":"one","summary":"summary of one"},{"id":3,"body":"three","summary":""}]`)
	expect("its question is closed", drive(&app, "GET", "/asks", "").response, `[]`)

	// 3. The process dies while it waits: only the first turn is in the journal.
	vow.call(&app, "POST", "/notes/3/summary", "")
	vow.close(&app)
	app = {}
	expect("reopen", vow.open(&app, routes, JOURNAL), "")
	expect("the open question survived", resume(&app), 1)
	expect("and got its answer", drive(&app, "GET", "/notes", "").response, `[{"id":1,"body":"one","summary":"summary of one"},{"id":3,"body":"three","summary":"summary of three"}]`)

	// 4. The same answer arrives twice.
	out, _ := vow.call(&app, "THEN", "/asks/3", `{"text":"again"}`)
	expect("a second answer changes nothing", len(out.effects), 0)

	expect("calls to the outside", outside_calls, 3)
	fmt.printfln("the slowest read during a 200 ms wait took %v", slowest)
}

expect :: proc(what: string, got, want: $T) {
	if got == want {
		fmt.printfln("ok     %s", what)
		return
	}
	fmt.printfln("FAILED %s\n  want %v\n  got  %v", what, want, got)
	os.exit(1)
}
