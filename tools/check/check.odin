// check is the one command that says whether a change is right. ./check builds and runs it.
//
//	lint      handlers stay inside the safe part of Odin and use only the words of vocabulary.txt
//	contract  contract.gen.odin, router.gen.odin and openapi.json are what contract.tsp says
//	compile   every handler fits its contract, also in the sandbox, and every warning is an error
//	queries   the database takes every query, a handler asks each file of queries/, and queries.txt says
//	          what each one does now
//	test      the framework and the emitter keep their promises, also under AddressSanitizer
//	stories   every story gets the answers it expects: natively under AddressSanitizer, twice, and then in
//	          the sandbox, with the same lines of the log each time. Together the stories show every way an
//	          operation can end, and no operation needs more memory than memory.txt says. An app with a
//	          database runs them on one of the same kind, which RUNIK_TEST_DATABASE names
//	caught    with a mistake anywhere in a handler, some story gets another answer
//	accepted  the contract, the stories and vocabulary.txt are the ones a human accepted
//
//	./check [--json] [--strict] [app]     default notes
//	./check --write-queries [app]   for ./generate: write the queries.txt and memory.txt of an app that compiles
//
// With --strict a step that did not run, or ran only in part, has failed. CI uses it: there, what did not run
// must not look like what passed.
//
// Exit code: 0 all is well, 1 something failed, 2 only a human is needed, for ./accept.
package check

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

ODIN :: ".odin/odin"
RESULT :: "build/check.json" // everything, however long
STRICT := []string{"-vet", "-strict-style", "-warnings-as-errors"}
ASAN := []string{"-debug", "-sanitize:address"}

Status :: enum {
	ok,
	failed,
	waits,
	skipped,
}

Problem :: struct {
	file:    string `json:"file,omitempty"`,
	line:    int `json:"line,omitempty"`,
	message: string `json:"message"`,
}

Step :: struct {
	name:     string `json:"name"`,
	status:   Status `json:"status"`,
	note:     string `json:"note,omitempty"`,
	problems: []Problem `json:"problems"`,
}

app := "notes"
root: string // of the project, with a slash at the end
strict: bool

main :: proc() {
	as_json, writes_queries := false, false
	for arg in os.args[1:] {
		if arg == "--json" {
			as_json = true
		} else if arg == "--write-queries" {
			writes_queries = true
		} else if arg == "--strict" {
			strict = true
		} else {
			app = strings.trim_suffix(arg, "/")
		}
	}
	if in_here := fmt.aprintf("apps/%s", app); os.exists(in_here) {
		app = in_here // for one of these the name is enough
	}
	dir, _ := os.get_working_directory(context.allocator)
	root = fmt.aprintf("%s/", dir)
	if _, exit_code := run({"test", "-f", in_app("contract.gen.odin")}); exit_code != 0 {
		fmt.eprintfln("%s is not an app: it has no contract.gen.odin", app)
		os.exit(1)
	}
	if writes_queries {
		// Only the program of the app can say what a query does and how much memory a request takes.
		compiles := compile().status == .ok
		write_queries(compiles)
		if reason := write_memory(compiles); reason != "" {
			fmt.printfln("%s is as it was: %s", in_app("memory.txt"), reason)
		}
		return
	}

	steps: [dynamic]Step
	add :: proc(steps: ^[dynamic]Step, as_json: bool, step: Step) -> Status {
		step := step
		if strict && step.status == .skipped {
			step.status = .failed
			// The note says what it needed.
			step.problems = slice.clone([]Problem{{message = "it did not run, and --strict counts that as failed"}})
		}
		append(steps, step)
		if !as_json {
			print_step(step)
		}
		return step.status
	}
	add(&steps, as_json, lint())
	add(&steps, as_json, contract())
	compiled := add(&steps, as_json, compile())
	add(&steps, as_json, queries() if compiled == .ok else Step{name = "queries", status = .skipped, note = "it does not compile"})
	add(&steps, as_json, test())
	told := add(&steps, as_json, stories() if compiled == .ok else Step{name = "stories", status = .skipped, note = "it does not compile"})
	add(&steps, as_json, caught() if told == .ok else Step{name = "caught", status = .skipped, note = "the stories have to pass first"})
	add(&steps, as_json, accepted())

	result := Status.ok
	for step in steps {
		if step.status == .failed || (step.status == .waits && result == .ok) {
			result = step.status
		}
	}
	text, _ := json.marshal(struct {
		result: Status `json:"result"`,
		steps:  []Step `json:"steps"`,
	}{result, steps[:]}, {pretty = true, use_enum_names = true, use_spaces = true, spaces = 2})
	_ = os.write_entire_file(RESULT, text)
	if as_json {
		fmt.println(string(text))
	}
	os.exit(1 if result == .failed else 2 if result == .waits else 0)
}

print_step :: proc(step: Step) {
	MOST_PROBLEMS :: 20
	MOST_LINES :: 30
	words := [Status]string{.ok = "ok", .failed = "FAILED", .waits = "WAITS for ./accept", .skipped = "skipped"}
	fmt.printf("%-9s %s", step.name, words[step.status])
	fmt.println(fmt.tprintf(": %s", step.note) if step.note != "" else "")
	for problem, i in step.problems {
		if i == MOST_PROBLEMS {
			fmt.printfln("    ... and %d more, in %s", len(step.problems) - i, RESULT)
			break
		}
		fmt.print("    ")
		if problem.file != "" {
			fmt.print(problem.file)
			if problem.line > 0 {
				fmt.printf(":%d", problem.line)
			}
			fmt.print(": ")
		}
		lines := strings.split_lines(problem.message)
		if len(lines) > MOST_LINES {
			lines = slice.concatenate([][]string{lines[:MOST_LINES], {fmt.tprintf("... and %d more lines, in %s", len(lines) - MOST_LINES, RESULT)}})
		}
		fmt.println(strings.join(lines, "\n    "))
	}
}

in_app :: proc(name: string) -> string {
	return fmt.aprintf("%s/%s", app, name)
}

// run gives back what a command printed, errors first, with paths as seen from the project.
run :: proc(command: []string, extra_env: []string = nil) -> (output: string, exit_code: int) {
	env: []string
	if extra_env != nil {
		current, _ := os.environ(context.allocator)
		env = slice.concatenate([][]string{current, extra_env})
	}
	state, stdout, stderr, err := os.process_exec({command = command, env = env}, context.allocator)
	if err != nil && !state.exited {
		return fmt.aprintf("cannot run %s: %v", command[0], err), 1
	}
	output, _ = strings.replace_all(fmt.aprintf("%s%s", stderr, stdout), root, "")
	return output, state.exit_code
}

odin :: proc(parts: ..[]string) -> []string {
	return slice.concatenate(parts)
}

passed :: proc(name: string, note := "") -> Step {
	return {name = name, note = note}
}

lint :: proc() -> Step {
	output, exit_code := run({"build/lint", app})
	if exit_code == 0 {
		return passed("lint")
	}
	return {name = "lint", status = .failed, problems = problems_in(output)}
}

// The emitter needs Node. Without it, `accepted` still notices when one of the files was edited.
contract :: proc() -> Step {
	NAME :: "contract"
	TSP :: "node_modules/.bin/tsp"
	if !os.exists(TSP) {
		return {name = NAME, status = .skipped, note = "./generate installs what it needs to read contract.tsp"}
	}
	os.remove("build/contract/database.gen.odin") // the emitter writes it only for an app with a database
	output, exit_code := run({TSP, "compile", in_app("contract.tsp"), "--emit", "runik-tsp", "--pretty=false", "--option", fmt.aprintf("runik-tsp.emitter-output-dir=%sbuild/contract", root), "--option", fmt.aprintf("runik-tsp.runik=%srunik", strings.repeat("../", strings.count(app, "/") + 1))})
	if exit_code != 0 {
		return {name = NAME, status = .failed, problems = problems_in(output, only_places = true)}
	}
	problems: [dynamic]Problem
	for name in ([]string{"contract.gen.odin", "router.gen.odin", "openapi.json", "database.gen.odin"}) {
		have, _ := os.read_entire_file(in_app(name), context.allocator)
		want, _ := os.read_entire_file(fmt.aprintf("build/contract/%s", name), context.allocator)
		if string(have) != string(want) {
			append(&problems, Problem{in_app(name), line_of_difference(have, want), "this is not what contract.tsp says: run ./generate, and never edit this file"})
		}
	}
	if len(problems) > 0 {
		return {name = NAME, status = .failed, problems = problems[:]}
	}
	return passed(NAME)
}

compile :: proc() -> Step {
	NAME :: "compile"
	EXPLAINABLE := []string{"-json-errors"}
	native := odin({ODIN, "build", app}, STRICT, {fmt.aprintf("-out:build/%s", name_of(app))})
	for command in ([][]string{native, module_of(app)}) {
		if output, exit_code := run(odin(command, EXPLAINABLE)); exit_code != 0 {
			return {name = NAME, status = .failed, problems = explain(output)}
		}
	}
	return passed(NAME)
}

// line_of_difference gives the first line where a file is not what it should be.
line_of_difference :: proc(have, want: []byte) -> int {
	same := 0
	for same < min(len(have), len(want)) && have[same] == want[same] {
		same += 1
	}
	return 1 + strings.count(string(have[:same]), "\n")
}

MADE_QUERIES :: "build/queries.txt"

// queries puts together how the handlers ask each query and what the database says it does, as queries.txt.
// A human reads its difference, so the one of the app has to be what the queries do now.
queries :: proc() -> Step {
	NAME :: "queries"
	txt := in_app("queries.txt")
	if !has_queries() {
		if os.exists(txt) {
			return {name = NAME, status = .failed, problems = slice.clone([]Problem{{txt, 1, "the app has no queries any more: run ./generate"}})}
		}
		return passed(NAME, fmt.aprintf("%s has no queries/, so there is nothing to describe", app))
	}
	problems, made := make_queries()
	if made {
		have, _ := os.read_entire_file(txt, context.allocator)
		want, _ := os.read_entire_file(MADE_QUERIES, context.allocator)
		if string(have) != string(want) {
			problem := Problem{txt, line_of_difference(have, want), "this is not what the handlers and the database say about the queries now: run ./generate, and never edit this file"}
			problems = slice.concatenate([][]Problem{problems, {problem}})
		}
	}
	if len(problems) > 0 {
		return {name = NAME, status = .failed, problems = problems}
	}
	return passed(NAME)
}

// write_queries is for ./generate.
write_queries :: proc(compiles: bool) {
	txt := in_app("queries.txt")
	if !has_queries() {
		os.remove(txt)
		return
	}
	reason := ""
	if !compiles {
		reason = "the app does not compile, ./check says why"
	} else if problems, made := make_queries(); !made {
		reason = problems[0].message if len(problems) > 0 else "nothing was made"
	}
	if reason != "" {
		fmt.printfln("%s is as it was: %s", txt, reason)
		return
	}
	text, _ := os.read_entire_file(MADE_QUERIES, context.allocator)
	if err := os.write_entire_file(txt, text); err != nil {
		fmt.eprintfln("cannot write %s: %v", txt, err)
		os.exit(1)
	}
}

has_queries :: proc() -> bool {
	infos, _ := os.read_all_directory_by_path(in_app("queries"), context.allocator)
	for info in infos {
		if strings.has_suffix(info.name, ".sql") {
			return true
		}
	}
	return false
}

// make_queries writes MADE_QUERIES. tools/queries finds where the handlers ask each query, the program of the
// app asks its database what each one does, and tools/queries puts the two together. That takes a store to
// try things in, so it is done again only when something it reads has changed.
make_queries :: proc() -> (problems: []Problem, made: bool) {
	STAMP :: "build/queries_made"
	ASKED :: "build/queries_asked.txt"
	DESCRIBED :: "build/queries_described.json"
	covered, _ := run({"sh", "-c", `cat "$0"/*.odin "$0"/queries/* "$0"/pages/* runik/*.odin runik/*/*.odin runik/http/*/*.odin tools/queries/*.odin tools/check/*.odin 2>&1`, app})
	fingerprint := hash_of(covered)
	if last, err := os.read_entire_file(STAMP, context.allocator); err == nil && string(last) == fingerprint && os.exists(MADE_QUERIES) {
		return nil, true
	}
	os.remove(STAMP)
	os.remove(MADE_QUERIES)
	asked, exit_code := run({"build/queries", app})
	if exit_code != 0 {
		return problems_in(asked), false
	}
	_ = os.write_entire_file(ASKED, asked)
	if problems = build_program(); len(problems) > 0 {
		return
	}
	env, missing := database_of(app)
	if missing != "" {
		return slice.clone([]Problem{{message = missing}}), false
	}
	output: string
	if output, exit_code = run({"sh", "-c", `"$0" queries "$1" >"$2"`, program_path(app), ASKED, DESCRIBED}, env); exit_code != 0 {
		return said_by_program(app, output), false
	}
	output, exit_code = run({"build/queries", app, DESCRIBED, MADE_QUERIES})
	if exit_code == 0 {
		_ = os.write_entire_file(STAMP, fingerprint)
	}
	return problems_in(output), os.exists(MADE_QUERIES)
}

// The program of the app is built once for all steps that need it.
program_built: bool
program_problems: []Problem

build_program :: proc() -> []Problem {
	if !program_built {
		if output, exit_code := run(program_of(app)); exit_code != 0 {
			program_problems = problems_in(output)
		}
		program_built = true
	}
	return program_problems
}

// test takes seconds and tests nothing of the app, so it runs only when something it covers has changed.
test :: proc() -> Step {
	NAME :: "test"
	STAMP :: "build/tests_passed"
	has_node := os.exists("node_modules/@typespec")
	database := os.get_env("RUNIK_TEST_DATABASE", context.allocator)

	covered, _ := run({"sh", "-c", fmt.aprintf("cat runik/*.odin runik/*/*.odin runik/http/*/*.odin runik/*/*/*.sql runik/paseto/v4.json runik/forms/* runik/router_suite/*.tsv apps/hello/*.odin apps/hello/stories/* apps/hello/web/* apps/hello/data/* apps/shop/*.odin apps/shop/*/* apps/arena/*.odin apps/arena/*/* apps/teams/*.odin apps/teams/*/* runik-tsp/*/*.js runik-tsp/*/*.tsp runik-tsp/test/everything/* runik-tsp/test/everything/*/* runik-tsp/test/everything/web/*/* runik-tsp/test/everything/web/*/*/* tools/check/*.odin tools/lint/*.odin tools/lint/refused/* tools/queries/*.odin tools/queries/example/* tools/queries/example/queries/* tools/mistakes/*.odin tools/mistakes/*/*.* tools/mistakes/*/queries/* tools/mistakes/*/stories/* tools/module setup; echo %v %v", has_node, database != "")})
	fingerprint := hash_of(covered)
	missing: [dynamic]string
	if database == "" {
		append(&missing, "Postgres (./serve sets it up)")
	}
	if !has_node {
		append(&missing, "the emitter (./generate installs it)")
	}
	note := fmt.aprintf("without the tests that need %s", strings.join(missing[:], " or ")) if len(missing) > 0 else ""
	// What passed so far still passed, so the stamp is written as without --strict.
	outcome := passed(NAME, note)
	if strict && len(missing) > 0 {
		outcome.status = .failed
		outcome.problems = slice.clone([]Problem{{message = "some tests did not run, and --strict counts that as failed"}})
	}
	if last, err := os.read_entire_file(STAMP, context.allocator); err == nil && string(last) == fingerprint {
		return outcome
	}

	// The first command that fails is enough to know, and all of them together take minutes.
	problems: [dynamic]Problem
	expect :: proc(problems: ^[dynamic]Problem, command: []string) -> bool {
		if len(problems) > 0 {
			return false
		}
		output, exit_code := run(command)
		if exit_code != 0 {
			// Only the first problems are shown, and the tests that pass print lines of the app too. So first comes what a
			// test that fails says, or why the program ended, and what is about requests comes last.
			others, requests := strings.builder_make(), strings.builder_make()
			rest := output
			for line in strings.split_lines_iterator(&rest) {
				switch {
				case is_about_request(line):
					fmt.sbprintln(&requests, line)
				case strings.has_prefix(line, "[ERROR]"), strings.contains(line, " assertion: "):
					append(problems, Problem{message = line})
				case:
					fmt.sbprintln(&others, line)
				}
			}
			append(problems, ..problems_in(strings.to_string(others)))
			append(problems, ..problems_in(strings.to_string(requests)))
		}
		return exit_code == 0
	}
	QUIET := []string{"-define:ODIN_TEST_FANCY=false", "-define:ODIN_TEST_LOG_LEVEL=error"}
	// Linux has two ways to wait for the network: io_uring, and epoll where that is forbidden, as it is in a container with the
	// usual settings. Of the two runs of each test, this one is on epoll.
	EPOLL :: "-define:ODIN_NBIO_BACKEND=epoll" when ODIN_OS == .Linux else "-define:ODIN_NBIO_BACKEND=auto"
	PLAIN := []string{"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", EPOLL}
	EMITTER := []string{"node", "--test", "--test-reporter=dot", "runik-tsp/test/emitter.test.js"}
	// stories_of plays the stories of another app than the one that this check is about, when it can be built.
	stories_of :: proc(problems: ^[dynamic]Problem, app: string) -> (is_built: bool) {
		if is_built = expect(problems, module_of(app)) && expect(problems, program_of(app)); is_built {
			env, _ := database_of(app)
			if output, exit_code := run({program_path(app), "stories", fmt.aprintf("%s/stories", app)}, env); exit_code != 0 {
				append(problems, ..said_by_program(app, output))
			}
		}
		return
	}
	// gate/run breaks something on purpose, and may know which tests have to notice. Those come before the others then.
	switch first := os.get_env("RUNIK_TEST_FIRST", context.allocator); first {
	case "":
	case "emitter":
		expect(&problems, EMITTER)
	case "apps/hello", "apps/shop", "apps/arena", "apps/teams", ALL_OF_ODIN:
		stories_of(&problems, first)
	case "runik/sandbox_test":
		if expect(&problems, module_of(first)) {
			expect(&problems, odin({ODIN, "test", first, with_module(first)}, QUIET, STRICT, {"-out:build/first_test"}))
		}
	case:
		words := strings.split(first, " ", context.allocator) // its package, and the flags that these tests need
		expect(&problems, odin({ODIN, "test", words[0]}, words[1:], QUIET, STRICT, {EPOLL} if words[0] == "runik" else nil, {"-out:build/first_test"}))
	}
	tests := []string{ODIN, "test", "runik"}
	// The server that is in front takes io_uring too, but the one behind it is on epoll in both runs, as ./release builds it.
	expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-define:RUNIK_ON_EPOLL=true", "-out:build/runik_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {EPOLL, "-out:build/runik_test_asan"}))
	// ./dev listens in its own way, on io_uring when it can, and counts the requests, messages and pieces of streams that are on their way.
	AS_DEV :: "-define:ODIN_TEST_NAMES=runik.many_clients_over_http,runik.every_stranger_hears_the_same,runik.a_body_waits_for_the_login,runik.keys_change_while_the_app_runs,runik.a_message_gets_the_answer_of_a_request,runik.a_login_ends_with_the_next_message,runik.an_answer_from_another_thread_comes_back,runik.a_message_leaves_nothing_behind,runik.who_listens_hears_what_is_told,runik.who_listens_is_looked_at_again,runik.a_body_comes_piece_by_piece,runik.an_answer_goes_out_piece_by_piece,runik.pieces_from_another_thread_come_back"
	expect(&problems, odin(tests, QUIET, STRICT, {"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:RUNIK_DEV=true", AS_DEV, "-out:build/runik_test_dev"}))
	tests = {ODIN, "test", "runik/router_suite"}
	expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/router_suite_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/router_suite_test_asan"}))
	tests = {ODIN, "test", "runik/https"}
	expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/https_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/https_test_asan"}))
	tests = {ODIN, "test", "runik/paseto"}
	expect(&problems, odin(tests, QUIET, STRICT, {"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-out:build/paseto_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/paseto_test_asan"}))
	tests = {ODIN, "test", "runik/ws"}
	expect(&problems, odin(tests, QUIET, STRICT, {"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-out:build/ws_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/ws_test_asan"}))
	tests = {ODIN, "test", "runik/waits"}
	expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/waits_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/waits_test_asan"}))
	tests = {ODIN, "test", "runik/live"}
	expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/live_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/live_test_asan"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-define:LIVE_OVER_TLS=true", "-define:LIVE_MANY=1", "-out:build/live_test_tls"}))
	// It fails when a kind of mistake in SQL is no longer made.
	expect(&problems, odin({ODIN, "test", "tools/mistakes"}, QUIET, STRICT, {"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-out:build/mistakes_test"}))
	if database != "" {
		// Every adapter has to pass the suite of runik/suite. These tests run it, and add what is only
		// about this one.
		tests = {ODIN, "test", "runik/postgres"}
		expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/postgres_test"}))
		expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/postgres_test_asan"}))
	}
	tests = {ODIN, "test", "runik/sqlite"}
	expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/sqlite_test"}))
	expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/sqlite_test_asan"}))
	for other in ON_BOTH {
		copy := fmt.aprintf("build/on_sqlite/%s_sqlite", name_of(other))
		if expect(&problems, {"sh", "-c", ON_SQLITE, other, copy}) && expect(&problems, module_of(copy)) && expect(&problems, program_of(copy)) {
			expect(&problems, {program_path(copy), "stories", fmt.aprintf("%s/stories", other)})
		}
	}
	if expect(&problems, module_of("runik/sandbox_test")) {
		tests = {ODIN, "test", "runik/sandbox_test", with_module("runik/sandbox_test")}
		expect(&problems, odin(tests, QUIET, STRICT, {"-out:build/sandbox_test"}))
		expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/sandbox_test_asan"}))
	}
	// Natively and in the sandbox, with the same answers, logs and random numbers.
	if database != "" && stories_of(&problems, ALL_OF_ODIN) {
		found, _ := uncaught(ALL_OF_ODIN)
		append(&problems, ..found)
	}
	// The other apps of this project show what notes does not: hello has no database, and nothing of one inside.
	for other in OTHERS {
		if other != "apps/hello" && database == "" {
			continue
		}
		stories_of(&problems, other)
	}
	append(&problems, ..what_the_lint_misses())
	append(&problems, ..what_queries_misses())
	expect(&problems, odin({ODIN, "check", "runik-tsp/test/everything"}, STRICT))
	expect(&problems, module_of("runik-tsp/test/everything"))
	// No other program has what ./dev builds in, the watching of files of the other system neither.
	OTHER_SYSTEM :: "-target:linux_arm64" when ODIN_OS == .Darwin else "-target:darwin_arm64"
	for target in ([]string{"", OTHER_SYSTEM, "-target:freestanding_wasm64p32"}) {
		expect(&problems, odin({ODIN, "check", "apps/notes", "-define:RUNIK_DEV=true"}, {target} if target != "" else nil, STRICT))
	}
	if has_node {
		expect(&problems, EMITTER)
		// The routers that the emitter writes have to answer what runik/router_suite asks, each for its own routes.
		if expect(&problems, {"node", "runik-tsp/suite/routers.js", "build/routers"}) {
			tests = {ODIN, "test", "build/routers"}
			expect(&problems, odin(tests, QUIET, STRICT, PLAIN, {"-out:build/routers_test"}))
			expect(&problems, odin(tests, QUIET, STRICT, ASAN, {"-out:build/routers_test_asan"}))
		}
	}
	if len(problems) > 0 {
		os.remove(STAMP)
		return {name = NAME, status = .failed, note = note, problems = problems[:]}
	}
	_ = os.write_entire_file(STAMP, fingerprint)
	return outcome
}

OTHERS := []string{"apps/hello", "apps/shop", "apps/arena", "apps/teams"}

// These run on both databases, with the same handlers and the same stories. Only the line that picks the
// database is another one, and the queries: runik/sqlite has them in its SQL.
ON_BOTH := []string{"apps/notes", "apps/shop", "apps/teams"}
ON_SQLITE :: `set -e
rm -rf "$1"
mkdir -p "$1/queries"
for file in "$0"/*.odin; do sed 's#"\.\./\.\./runik#"../../../runik#; s#/postgres"#/sqlite"#' "$file" >"$1/$(basename "$file")"; done
ours="runik/sqlite/$(basename "$0")"
[ ! -d "$ours" ] || cp "$ours"/*.sql "$1/queries/"
[ ! -d "$0/web" ] || cp -R "$0/web" "$1/"`

// ALL_OF_ODIN is an app whose handlers use everything the lint allows.
ALL_OF_ODIN :: "tools/mistakes/all_of_odin"

// what_the_lint_misses gives the lint a file where every line that it has to refuse ends with what it has to
// say, as in `counter: int //! a handler has no global variables`. In ALL_OF_ODIN it has nothing to say.
what_the_lint_misses :: proc() -> []Problem {
	REFUSED :: "tools/lint/refused"
	output, _ := run({"build/lint", ALL_OF_ODIN})
	problems: [dynamic]Problem
	append(&problems, ..problems_in(output))

	output, _ = run({"build/lint", REFUSED})
	said: [dynamic]Problem
	append(&said, ..problems_in(output))
	text, _ := os.read_entire_file(REFUSED + "/handlers.odin", context.allocator)
	rest := string(text)
	for number := 1; rest != ""; number += 1 {
		line, _ := strings.split_lines_iterator(&rest)
		_, _, wanted := strings.partition(line, " //! ")
		for message in strings.split_iterator(&wanted, " | ") {
			is_said := false
			for problem, i in said {
				if problem.line == number && problem.message == message {
					unordered_remove(&said, i)
					is_said = true
					break
				}
			}
			if !is_said {
				append(&problems, Problem{REFUSED + "/handlers.odin", number, fmt.aprintf("the lint does not say: %s", message)})
			}
		}
	}
	for problem in said {
		append(&problems, Problem{problem.file, problem.line, fmt.aprintf("nobody expects the lint to say: %s", problem.message)})
	}
	return problems[:]
}

// what_queries_misses runs tools/queries on an example of every way a handler can ask a query, with what a
// program could say about them, and compares what it writes and says with what it has to.
what_queries_misses :: proc() -> []Problem {
	EXAMPLE :: "tools/queries/example"
	MADE :: "build/queries_example.txt"
	SAID :: "build/queries_example_said.txt"
	output, _ := run({"build/queries", EXAMPLE, EXAMPLE + "/described.json", MADE})
	_ = os.write_entire_file(SAID, output)
	problems: [dynamic]Problem
	for pair in ([][2]string{{EXAMPLE + "/queries.txt", MADE}, {EXAMPLE + "/said.txt", SAID}}) {
		if difference, exit_code := run({"diff", "-U1", "-L", "wanted", "-L", "made", pair[0], pair[1]}); exit_code != 0 {
			append(&problems, Problem{pair[0], 1, fmt.aprintf("tools/queries does something else now\n%s", difference)})
		}
	}
	return problems[:]
}

stories :: proc() -> Step {
	NAME :: "stories"
	if problems := build_program(); len(problems) > 0 {
		return {name = NAME, status = .failed, problems = problems}
	}
	env, missing := database_of(app)
	if missing != "" {
		return {name = NAME, status = .failed, problems = slice.clone([]Problem{{message = missing}})}
	}
	output, exit_code := run({program_path(app), "stories", in_app("stories"), "--memory", MEASURED}, env)
	if exit_code != 0 {
		return {name = NAME, status = .failed, problems = said_by_program(app, output)}
	}
	if !os.exists(in_app("memory.txt")) {
		return passed(NAME, "./generate writes memory.txt, which says how much memory each operation takes")
	}
	if problems := more_memory(); len(problems) > 0 {
		return {name = NAME, status = .failed, problems = problems}
	}
	return passed(NAME)
}

// What the stories measured: for each operation, the most memory that one request took in the sandbox.
MEASURED :: "build/memory_measured.txt"

// memory.txt says how much memory one request of each operation may take in the stories, as a human accepted
// it. It is rounded up to a power of two, and at least 1 KB, so that a small change does not change it and
// somebody still reads the difference:
//
//	GET /notes	4 KB
//
// A request that needs more fails the step until ./generate has written the new size for a human to accept.
// ./generate keeps a size while the operation fits it, and makes it smaller only at a quarter of it.
Measured :: struct {
	pattern: string,
	bytes:   int,
	at:      string, // the line of the story
}

read_measured :: proc() -> []Measured {
	text, _ := os.read_entire_file(MEASURED, context.allocator)
	list: [dynamic]Measured
	rest := string(text)
	for line in strings.split_lines_iterator(&rest) {
		if columns := strings.split(line, "\t"); len(columns) == 3 {
			append(&list, Measured{columns[0], strconv.parse_int(columns[1]) or_else 0, columns[2]})
		}
	}
	return list[:]
}

// read_memory gives the sizes of memory.txt in KB, by operation, and the line of each.
read_memory :: proc() -> (sizes: map[string][2]int) {
	text, _ := os.read_entire_file(in_app("memory.txt"), context.allocator)
	rest := string(text)
	for number := 1; rest != ""; number += 1 {
		line, _ := strings.split_lines_iterator(&rest)
		pattern, _, size := strings.partition(line, "\t")
		if kb, ok := strconv.parse_int(strings.trim_suffix(size, " KB")); ok && !strings.has_prefix(line, "#") {
			sizes[pattern] = {kb, number}
		}
	}
	return
}

kb_for :: proc(bytes: int) -> int {
	kb := 1
	for kb * 1024 < bytes {
		kb *= 2
	}
	return kb
}

more_memory :: proc() -> []Problem {
	txt := in_app("memory.txt")
	sizes := read_memory()
	problems: [dynamic]Problem
	for m in read_measured() {
		accepted, is_known := sizes[m.pattern]
		switch {
		case !is_known:
			append(&problems, Problem{txt, 1, fmt.aprintf("%s is not in it: run ./generate", m.pattern)})
		case m.bytes > accepted[0] * 1024:
			append(&problems, Problem{txt, accepted[1], fmt.aprintf("%s needs more memory than %d KB: %d bytes in %s. Run ./generate, and a human looks at the difference", m.pattern, accepted[0], m.bytes, m.at)})
		}
		delete_key(&sizes, m.pattern)
	}
	for pattern, accepted in sizes {
		append(&problems, Problem{txt, accepted[1], fmt.aprintf("no story runs %s any more: run ./generate", pattern)})
	}
	return problems[:]
}

// write_memory is for ./generate.
write_memory :: proc(compiles: bool) -> (reason: string) {
	if !compiles || len(build_program()) > 0 {
		return "the app does not compile, ./check says why"
	}
	env, missing := database_of(app)
	if missing != "" {
		return missing
	}
	if _, exit_code := run({program_path(app), "stories", in_app("stories"), "--memory", MEASURED}, env); exit_code != 0 {
		return "the stories do not pass, ./check says why"
	}
	sizes := read_memory()
	b := strings.builder_make()
	strings.write_string(&b, "# The most memory that one request of each operation takes in the stories, in the sandbox, rounded up to a\n")
	strings.write_string(&b, "# power of two. ./check says when one needs more. ./generate writes this file, and a human accepts it.\n")
	for m in read_measured() {
		kb := kb_for(m.bytes)
		if accepted, is_known := sizes[m.pattern]; is_known && m.bytes <= accepted[0] * 1024 && kb * 4 > accepted[0] {
			kb = accepted[0]
		}
		fmt.sbprintfln(&b, "%s\t%d KB", m.pattern, kb)
	}
	if err := os.write_entire_file(in_app("memory.txt"), b.buf[:]); err != nil {
		return fmt.aprintf("cannot write it: %v", err)
	}
	return ""
}

// said_by_program reads the problems that the program of an app prints. It names a query or a page as the app
// does, "queries/send.sql:4", and here it is seen from the project.
said_by_program :: proc(dir, output: string) -> []Problem {
	problems := problems_in(output)
	for &problem in problems {
		if strings.has_prefix(problem.file, "queries/") || strings.has_prefix(problem.file, "pages/") || strings.has_prefix(problem.file, "web/") || strings.has_prefix(problem.file, "data/") {
			problem.file = fmt.aprintf("%s/%s", dir, problem.file)
		}
	}
	return problems
}

caught :: proc() -> Step {
	NAME :: "caught"
	STAMP :: "build/caught_passed"
	covered, _ := run({"sh", "-c", `cat "$0"/*.odin "$0"/queries/* "$0"/pages/* "$0"/data/* "$0"/stories/* "$0"/uncaught.txt runik/*.odin runik/*/*.odin runik/http/*/*.odin tools/check/*.odin tools/mistakes/*.odin tools/module setup 2>&1`, app})
	fingerprint := hash_of(covered)
	last, _ := os.read_entire_file(STAMP, context.allocator)
	if known, _, note := strings.partition(string(last), " "); known == fingerprint {
		return passed(NAME, note)
	}
	problems, note := uncaught(app)
	if len(problems) > 0 {
		os.remove(STAMP)
		return {name = NAME, status = .failed, note = note, problems = problems}
	}
	_ = os.write_entire_file(STAMP, fmt.aprintf("%s %s", fingerprint, note))
	return passed(NAME, note)
}

// database_of says where the stories of an app run: in the Postgres that RUNIK_TEST_DATABASE names. Each run has
// a store of its own there. SQLite is a part of the program and makes itself a file, so it needs nothing.
database_of :: proc(dir: string) -> (env: []string, missing: string) {
	name, _ := run({program_path(dir), "database"})
	name = strings.trim_space(name)
	if name == "none" || name == "sqlite" {
		return slice.clone([]string{"DATABASE_URL="}), ""
	}
	address := os.get_env("RUNIK_TEST_DATABASE", context.allocator)
	if address == "" {
		return nil, fmt.aprintf("%s keeps its rows in %s, and its stories run on one. ./serve sets up the one of compose.yaml, or name another in RUNIK_TEST_DATABASE", dir, name)
	}
	return slice.clone([]string{fmt.aprintf("DATABASE_URL=%s", address)}), ""
}

// Mistake is a line that tools/mistakes prints.
Mistake :: struct {
	file:       string,
	line:       int,
	handler:    string,
	what:       string,
	is_noticed: bool,
	is_reached: bool, // by a story
}

// uncaught makes the handlers of an app wrong in one place at a time, runs the stories on each, and names
// the mistakes that no story notices. uncaught.txt has the ones that no request can show, and why:
//
//	notes_list: `limit = limit` is left out
//	    More notes are read than the page needs, and none of them is used.
uncaught :: proc(dir: string) -> (problems: []Problem, note: string) {
	// The copy lies as deep as the app, so what it imports is in the same direction.
	copy, module := fmt.aprintf("build/wrong/%s", dir), fmt.aprintf("build/%s_wrong.wasm", name_of(dir))
	run({"sh", "-c", `rm -rf "$0" && mkdir -p "$0" && ln -sfn "$PWD/runik" build/wrong/runik`, copy})
	mistakes: []Mistake
	refused: [dynamic]string // by the compiler, and queries by the database
	for {
		output, exit_code := run(slice.concatenate([][]string{{"build/mistakes", dir, copy}, refused[:]}))
		if exit_code != 0 {
			return problems_in(output), ""
		}
		if mistakes = read_mistakes(output); len(mistakes) == 0 {
			return
		}
		output, exit_code = run({"tools/module", copy, module, "-o:minimal", "-define:RUNIK_MISTAKES=true"})
		if exit_code == 0 {
			break
		}
		// A mistake can be one that nobody could make, such as -1 where the type has no such number.
		before, rest := len(refused), output
		for line in strings.split_lines_iterator(&rest) {
			if number := mistake_at(line); number != "" && !slice.contains(refused[:], number) {
				append(&refused, number)
			}
		}
		if len(refused) == before {
			return problems_in(output), ""
		}
	}

	env, missing := database_of(dir)
	if missing != "" {
		return slice.clone([]Problem{{message = missing}}), note
	}
	// The copy has a file for each wrong query, and one that names the steps to leave out. The program reads both.
	output, exit_code := run({program_path(dir), "caught", module, fmt.aprint(len(mistakes)), fmt.aprintf("%s/stories", dir), copy}, env)
	if exit_code != 0 {
		return said_by_program(dir, output), note
	}
	said := output
	for line in strings.split_lines_iterator(&said) {
		number, _, how := strings.partition(line, " ")
		if strings.has_prefix(how, "refused") { // a wrong query that the database does not take
			append(&refused, number)
		}
	}
	if len(refused) > 0 {
		note = fmt.aprintf("without %d of %d mistakes, which the compiler or the database refuses", len(refused), len(mistakes))
	}
	for &m, i in mistakes {
		number := fmt.tprint(i + 1)
		m.is_reached = !slice.contains(refused[:], number)
		m.is_noticed = m.is_reached
	}
	for line in strings.split_lines_iterator(&output) {
		number, _, how := strings.partition(line, " ")
		if i, ok := strconv.parse_int(number); ok && !slice.contains(refused[:], number) {
			mistakes[i - 1].is_noticed = false
			mistakes[i - 1].is_reached = how != "unreached"
		}
	}
	return compare_with_reasons(mistakes, refused[:], fmt.aprintf("%s/uncaught.txt", dir)), note
}

// mistake_at gives the number of the mistake that the compiler complains about in a line such as
// "build/wrong/apps/notes/notes.odin(12:80) Error: ...". In the copy its number stands before what is wrong, or
// right there when the wrong and the right one do not fit together.
mistake_at :: proc(complaint: string) -> (number: string) {
	file, _, rest := strings.partition(complaint, "(")
	place, _, what := strings.partition(rest, ")")
	line_text, _, column_text := strings.partition(place, ":")
	line, column := strconv.parse_int(line_text) or_else 0, strconv.parse_int(column_text) or_else 0
	if !strings.has_prefix(what, " Error") || line == 0 || column == 0 {
		return ""
	}
	text, _ := os.read_entire_file(file, context.allocator)
	lines := strings.split_lines(string(text))
	if line > len(lines) {
		return ""
	}
	CALL :: "runik_mistakes.mistake("
	here := min(column - 1, len(lines[line - 1]))
	before, after := lines[line - 1][:here], strings.trim_left(lines[line - 1][here:], "(!")
	for word in ([]string{"forget", "ignore"}) {
		after = strings.trim_prefix(after, fmt.tprintf("runik_mistakes.%s(", word))
	}
	if strings.has_prefix(after, CALL) {
		number, _, _ = strings.partition(after[len(CALL):], ")")
	} else if at := strings.last_index(before, CALL); at >= 0 {
		number, _, _ = strings.partition(before[at + len(CALL):], ")")
	}
	return
}

read_mistakes :: proc(output: string) -> []Mistake {
	mistakes: [dynamic]Mistake
	rest := output
	for line in strings.split_lines_iterator(&rest) {
		if columns := strings.split(line, "\t"); len(columns) == 4 {
			number, _ := strconv.parse_int(columns[1])
			append(&mistakes, Mistake{file = columns[0], line = number, handler = columns[2], what = columns[3]})
		}
	}
	return mistakes[:]
}

compare_with_reasons :: proc(mistakes: []Mistake, refused: []string, path: string) -> []Problem {
	Known :: struct {
		line:       int, // of the file
		handler:    string,
		what:       string,
		has_reason: bool,
	}
	known: [dynamic]Known
	text, _ := os.read_entire_file(path, context.allocator)
	rest := string(text)
	waiting := 0 // the first one without a reason
	for number := 1; rest != ""; number += 1 {
		line, _ := strings.split_lines_iterator(&rest)
		switch {
		case strings.trim_space(line) == "" || strings.has_prefix(line, "#"):
		case line[0] == ' ' || line[0] == '\t':
			for &k in known[waiting:] {
				k.has_reason = true
			}
			waiting = len(known)
		case:
			handler, _, what := strings.partition(line, ": ")
			append(&known, Known{number, handler, what, false})
		}
	}

	problems: [dynamic]Problem
	for m, i in mistakes {
		if m.is_noticed || slice.contains(refused, fmt.tprint(i + 1)) {
			continue
		}
		is_known := false
		for k in known {
			is_known ||= k.handler == m.handler && k.what == m.what
		}
		if !is_known && m.is_reached {
			append(&problems, Problem{m.file, m.line, fmt.aprintf("no story notices when %s", m.what)})
		} else if !is_known && strings.has_prefix(m.what, "no story goes into ") {
			// The mistake stops the program there, which every story that gets there notices.
			append(&problems, Problem{m.file, m.line, fmt.aprintf("%s: write one that does", m.what)})
		} else if !is_known && (len(problems) == 0 || problems[len(problems) - 1].line != m.line) {
			append(&problems, Problem{m.file, m.line, fmt.aprintf("no story gets here, so none notices when %s", m.what)})
		}
	}
	for k in known {
		problem := fmt.aprintf("%s has no such mistake: take this line away, or write what ./check says", k.handler)
		for m in mistakes {
			if k.handler == m.handler && k.what == m.what {
				problem = "a story notices this one: take this line away" if m.is_noticed else "" if k.has_reason else "say below it why no request can show this"
			}
		}
		if problem != "" {
			append(&problems, Problem{path, k.line, problem})
		}
	}
	return problems[:]
}

// module_of builds the handlers of an app for the sandbox, and with_module puts them inside the program.
module_of :: proc(dir: string) -> []string {
	return odin({"tools/module", dir, module_path(dir)}, STRICT)
}

with_module :: proc(dir: string) -> string {
	return fmt.aprintf("-define:RUNIK_MODULE=%s%s", root, module_path(dir))
}

module_path :: proc(dir: string) -> string {
	return fmt.aprintf("build/%s.wasm", name_of(dir))
}

// program_of builds an app with its module inside, under AddressSanitizer. It runs stories, and it can try
// them on handlers that are wrong.
program_of :: proc(dir: string) -> []string {
	return odin({ODIN, "build", dir, with_module(dir), "-define:RUNIK_MISTAKES=true"}, STRICT, ASAN, {fmt.aprintf("-out:%s", program_path(dir))})
}

program_path :: proc(dir: string) -> string {
	return fmt.aprintf("build/%s_asan", name_of(dir))
}

name_of :: proc(dir: string) -> string {
	return dir[strings.last_index_byte(dir, '/') + 1:]
}

// accepted.txt has the git hash of every file that a human has to agree with. The contract is one, a story
// is what the app promises to do with it, and vocabulary.txt is what a handler can reach. The .gen.odin
// files are compiled into the app, and without Node nothing else compares them with the contract.
accepted :: proc() -> Step {
	problems: [dynamic]Problem
	words, _ := run({"build/lint", "words"})
	if have, _ := os.read_entire_file("vocabulary.txt", context.allocator); string(have) != words {
		append(&problems, Problem{file = "vocabulary.txt", message = difference("vocabulary.txt", words)})
	}

	files: [dynamic]string
	append(&files, in_app("contract.tsp"), in_app("contract.gen.odin"))
	for name in ([]string{"router.gen.odin", "database.gen.odin", "uncaught.txt", "queries.txt", "memory.txt"}) {
		if os.exists(in_app(name)) {
			append(&files, in_app(name))
		}
	}
	infos, _ := os.read_all_directory_by_path(in_app("stories"), context.allocator)
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for info in infos {
		append(&files, in_app(fmt.aprintf("stories/%s", info.name)))
	}
	text, _ := os.read_entire_file(in_app("accepted.txt"), context.allocator)
	rest := string(text)
	for line in strings.split_lines_iterator(&rest) {
		known, _, file := strings.partition(line, " ")
		if strings.has_prefix(line, "#") {
			continue
		}
		i, is_there := slice.linear_search(files[:], file)
		if !is_there {
			append(&problems, Problem{file = file, message = "it is gone, and a human had accepted it"})
			continue
		}
		unordered_remove(&files, i)
		content, _ := os.read_entire_file(file, context.allocator)
		if hash_of(fmt.aprintf("blob %d\x00%s", len(content), string(content))) != known {
			append(&problems, Problem{file = file, message = "it changed since a human accepted it"})
		}
	}
	for file in files {
		append(&problems, Problem{file = file, message = "no human has accepted it yet"})
	}
	slice.sort_by(problems[:], proc(a, b: Problem) -> bool {return a.file < b.file})
	return {name = "accepted", status = .waits if len(problems) > 0 else .ok, problems = problems[:]}
}

// hash_of a "blob" gives what `git hash-object` gives.
hash_of :: proc(text: string) -> string {
	return string(hex.encode(hash.hash_string(.Insecure_SHA1, text)))
}

difference :: proc(file, now: string) -> string {
	_ = os.write_entire_file("build/vocabulary.txt", now)
	output, _ := run({"diff", "-U0", "-L", "accepted", "-L", "now", file, "build/vocabulary.txt"})
	return output
}

// is_about_request knows the lines that an app writes about its requests: "2026-12-25T18:16:12.041262Z 5ez-m1 GET /me ...".
is_about_request :: proc(line: string) -> bool {
	return len(line) > 28 && line[4] == '-' && line[7] == '-' && line[10] == 'T' && strings.index(line[:28], "Z ") >= 19
}

// problems_in reads the places out of what a tool printed: "file(12:3) text", "file:12:3 - error text" and
// "file:12: text". Lines that follow without a place belong to the problem before them.
problems_in :: proc(output: string, only_places := false) -> []Problem {
	problems: [dynamic]Problem
	rest := output
	for line in strings.split_lines_iterator(&rest) {
		if strings.trim_space(line) == "" {
			continue
		}
		if file, number, message, ok := split_place(line); ok {
			append(&problems, Problem{file, number, message})
		} else if len(problems) > 0 && !only_places {
			last := &problems[len(problems) - 1]
			last.message = fmt.aprintf("%s\n%s", last.message, line)
		} else if !only_places {
			append(&problems, Problem{message = line})
		}
	}
	return problems[:]
}

split_place :: proc(line: string) -> (file: string, number: int, message: string, ok: bool) {
	// A file of web has any name, and the place of the whole file: "web/site.css:1: GET /site.css has ...".
	if at := strings.index(line, ":1: "); strings.has_prefix(line, "web/") && at > 0 && !strings.contains_any(line[:at], " \t") {
		return line[:at], 1, line[at + 4:], true
	}
	// The end of a file name comes first: "apps/notes/notes.odin(" or "apps/notes/contract.tsp:".
	for suffix in ([]string{".odin", ".tsp", ".tsv", ".txt", ".js", ".sql", ".html", ".json"}) {
		at := strings.index(line, suffix)
		if at < 0 || strings.contains_any(line[:at], " \t") {
			continue
		}
		end := at + len(suffix)
		if end >= len(line) || (line[end] != '(' && line[end] != ':') {
			continue
		}
		digits := 0
		for end + 1 + digits < len(line) && line[end + 1 + digits] >= '0' && line[end + 1 + digits] <= '9' {
			digits += 1
		}
		// A whole file has no line: "apps/shop/queries/old.sql: no story runs it".
		if digits == 0 && strings.has_prefix(line[end:], ": ") {
			return line[:end], 0, line[end + 2:], true
		}
		number = strconv.parse_int(line[end + 1:end + 1 + digits], 10) or_continue
		message = line[end + 1 + digits:]
		message = strings.trim_left(message, ":0123456789) ")
		message = strings.trim_prefix(message, "- error ")
		message = strings.trim_prefix(message, "Error: ")
		return line[:end], number, message, true
	}
	return
}

// explain turns what the compiler says into the words of a contract. A refused right is reported in the
// framework, where the rule is written, but the mistake is in the handler.
explain :: proc(output: string) -> []Problem {
	Place :: struct {
		file: string,
		line: int,
	}
	Compiler :: struct {
		errors: []struct {
			pos:  Place,
			msgs: []string,
		},
	}
	said: Compiler
	start := strings.index_byte(output, '{')
	if start < 0 || json.unmarshal_string(output[start:], &said) != nil {
		return problems_in(output)
	}

	between :: proc(text, before, after: string) -> string {
		_, _, tail := strings.partition(text, before)
		inside, _, _ := strings.partition(tail, after)
		return inside
	}
	problems: [dynamic]Problem
	for error in said.errors {
		text := strings.join(error.msgs, "\n")
		problem := Problem{error.pos.file, error.pos.line, text}
		first := error.msgs[0]
		switch {
		case strings.contains(text, " in Allowed)"):
			for message in error.msgs {
				if file, line, _, ok := split_place(message); ok {
					problem.file, problem.line = file, line
				}
			}
			right, row := between(text, "(.", " in Allowed)"), between(text, "Row :: ", ";")
			decorators := [][2]string{{"Read", "reads"}, {"Create", "creates"}, {"Update", "updates"}, {"Delete", "deletes"}}
			for pair in decorators {
				if pair[0] == right {
					problem.message = fmt.aprintf("the contract does not let this operation %s %s: it has no @%s(%s)", strings.to_lower(right), row, pair[1], row)
				}
			}
		case strings.contains(first, "procedure group 'runik.find'"):
			row, key := between(text, "$Row=", ","), between(text, "$Key=", ",")
			problem.message = fmt.aprintf("this runik.find does not fit. The text names a field of %s, the value has the type of that field, as in i64(5) or Order_State.paid, and after is a %s", row, key)
		case strings.contains(first, "procedure group 'runik."):
			row, key := between(text, "$Row=", ","), between(text, "$Key=", ",")
			problem.message = fmt.aprintf("this runik.%s does not fit. The id of a %s is a %s, and what may follow is a failure that the contract gives this operation", between(first, "'runik.", "'"), row, key)
		case strings.contains(first, "_Id' in a procedure argument"):
			problem.message = fmt.aprintf("the type of this id is %s, and it has to be %s: the id of one table does not fit another", between(first, "of type '", "'"), between(first, " to '", "'"))
		case strings.contains(first, "requires that its results must be handled"):
			problem.message = fmt.aprintf("nobody looks at what %s says: put `or_return` after it, or ask with it in an `if`", between(first, "'", "'"))
		case strings.has_prefix(first, "Unhandled switch case"):
			// The compiler goes on to recommend #partial, which the lint refuses.
			forgotten := strings.fields(between(text, ":", "Suggestion"))
			problem.message = fmt.aprintf("this switch forgets %s", strings.join(forgotten, ", "))
		case strings.contains(first, "Cannot assign end value of type 'bool'"):
			problem.message = "without a failure there is nothing `or_return` could answer with, as in runik.read(&caps.notes, id, Not_Found{\"no such note\"})"
		case strings.contains(first, "_Caps' has no field"):
			problem.message = fmt.aprintf("the contract gives this operation nothing called %s", between(first, "has no field '", "'"))
		case strings.contains(first, "_Error' in return statement") || strings.contains(first, "_Error' in a procedure argument"):
			problem.message = fmt.aprintf("the contract does not let this operation fail with %s: it is not in %s", between(first, "of type '", "'"), between(first, " to '", "'"))
		case problem.file == in_app("contract.gen.odin"):
			name := between(first, "Undeclared name: ", "\n") if strings.has_prefix(first, "Undeclared") else between(first, "Cannot assign value '", "'")
			if file, line, ok := declaration_of(name); ok {
				problem.file, problem.line = file, line
				problem.message = fmt.aprintf("%s does not have the type the contract gives it\n%s", name, strings.join(error.msgs[2:], "\n"))
			} else {
				problem.message = fmt.aprintf("this handler is missing: %s", signature_of(name))
			}
		}

		// One mistake on a line tends to cause more on the same line. The explained one says enough.
		is_new := true
		for &earlier in problems {
			if earlier.file == problem.file && earlier.line == problem.line {
				is_new = false
				if problem.message != text {
					earlier = problem
				}
			}
		}
		if is_new {
			append(&problems, problem)
		}
	}
	return problems[:]
}

// signature_of gives the first line of a handler as the contract wants it: "notes_pin :: proc(...) -> (...)".
signature_of :: proc(handler: string) -> string {
	text, _ := os.read_entire_file(in_app("contract.gen.odin"), context.allocator)
	rest := string(text)
	for line in strings.split_lines_iterator(&rest) {
		type, _, signature := strings.partition(line, " :: #type ")
		if signature != "" && strings.to_lower(type) == handler {
			return fmt.aprintf("%s :: %s", handler, signature)
		}
	}
	return handler
}

declaration_of :: proc(name: string) -> (file: string, line: int, ok: bool) {
	infos, _ := os.read_all_directory_by_path(app, context.allocator)
	for info in infos {
		if !strings.has_suffix(info.name, ".odin") || strings.has_suffix(info.name, ".gen.odin") {
			continue
		}
		text, _ := os.read_entire_file(in_app(info.name), context.allocator)
		rest := string(text)
		for number := 1; rest != ""; number += 1 {
			content, _ := strings.split_lines_iterator(&rest)
			if strings.has_prefix(content, fmt.tprintf("%s ::", name)) {
				return in_app(info.name), number, true
			}
		}
	}
	return
}
