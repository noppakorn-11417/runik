#+build !freestanding
package runik

import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ./check wants to know which mistakes in a handler no story would notice. tools/mistakes writes a copy of
// the handlers that has them all in it, counted from 1. This runs the stories on that copy, with one mistake
// switched on at a time. The mistakes in queries come after those of the handlers. tools/mistakes writes each
// wrong query into a file of its own, such as "0017 orders.sql", and while mistake 17 is on, the handlers get
// that text when they ask for orders.sql. The last ones are the steps: each operation has to do without each of
// its steps once, and left_out.tsv says which number means which.

// The copy asks at every place whether a mistake is switched on, and the compiler makes it less fast. For
// most requests it takes up to 5 times the work of the handler, and 31 times in a loop that only calculates.
@(private = "file")
MOST_WORK_OF_A_COPY :: 100 * WORK_LIMIT

// A wrong query can go on for ever, such as a recursive one that never stops. That counts as noticed, so the
// database does not have to work on it for long. The queries of a story take a few milliseconds. On a busy
// machine a right one can take longer, so a story that notices only because a question was stopped, or that the
// database ended, runs again with the patience of the app, and only that counts.
@(private = "file")
PATIENCE_OF_A_MISTAKE :: 250 * time.Millisecond

// Wrong_Text is a query that tools/mistakes made wrong.
@(private = "file")
Wrong_Text :: struct {
	mistake: int,
	name:    string, // of the right one
	text:    string,
	refused: string, // by the database
}

// These are filled in before an app opens, and only read afterwards.
@(private = "file")
contract_of_the_app: proc(app: ^App)
@(private = "file")
wrong_texts: []Wrong_Text

// Scene is one line of a story.
@(private = "file")
Scene :: struct {
	at:    string, // the file and the line
	told:  Told,
	limit: int, // of work. A mistake may take as much as the handler may, as if the copy were not slower
}

@(private = "file")
Story :: struct {
	scenes: []Scene,
	passed: Passed, // the mistakes it comes by, so the only ones it can notice
}

// Every mistake that is a step left out, and nil for the others.
@(private = "file")
Without :: []^Left_Out

@(private = "file")
Trial :: struct {
	contract: proc(app: ^App),
	sandbox:  Sandbox,
	stories:  []Story,
	noticed:  []bool, // of each mistake
	wrong:    []^Wrong_Text, // of each mistake, nil for one in a handler
	without:  Without,
	next:     int,
	lost:     int, // a mistake that was tried while the database did not answer
}

// caught prints the number of every mistake that no story notices, and whether a story gets to it at all. `copy` is the
// folder that tools/mistakes has written.
@(private)
caught :: proc(contract: proc(app: ^App), module_path, count_text, dir, copy: string) -> (exit_code: int) {
	complain :: proc(format: string, args: ..any) -> int {
		fmt.eprintfln(format, ..args)
		return 1
	}
	count, _ := strconv.parse_int(count_text)
	if count >= MOST_MISTAKES {
		return complain("there are %d mistakes to try, and %d is the most", count, MOST_MISTAKES - 1)
	}
	problem: string
	if wrong_texts, problem = read_wrong_texts(fmt.aprintf("%s/wrong_queries", copy), count); problem != "" {
		return complain("%s", problem)
	}
	// Both copies of the handlers share one store on this thread, one after the other. This app has every
	// wrong query, so the database reads each once and says which ones it does not take.
	contract_of_the_app = contract
	app, wrong: App
	if problem = open_to_try(&app, with_wrong_queries, module_inside()); problem != "" {
		return complain("%s", problem)
	}
	defer close(&app)
	for &w in wrong_texts {
		w.refused = app.queries[hash.fnv64a(transmute([]byte)w.text)].refused
	}
	without: Without
	if without, problem = read_left_out(&app, fmt.aprintf("%s/left_out.tsv", copy), count); problem != "" {
		return complain("%s", problem)
	}
	wrong.memory = context.allocator
	contract(&wrong)
	when MODULE != "" {
		module, err := os.read_entire_file(module_path, context.allocator)
		if err != nil {
			return complain("cannot read %s: %v", module_path, err)
		}
		if problem = open_sandbox(&wrong, module); problem != "" {
			return complain("the handlers with mistakes in them do not open: %s", problem)
		}
	} else {
		return complain("the stories are tried on handlers with mistakes in the sandbox, and this program has none")
	}

	files, dir_err := os.read_all_directory_by_path(dir, context.allocator)
	if dir_err != nil {
		return complain("cannot read %s: %v", dir, dir_err)
	}
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	stories: [dynamic]Story
	for file in files {
		if strings.has_suffix(file.name, ".tsv") {
			story: Story
			if story, problem = rehearse(&app, &wrong.sandbox, fmt.aprintf("%s/%s", dir, file.name), without); problem != "" {
				return complain("%s", problem)
			}
			append(&stories, story)
		}
	}
	// One story that notices is enough, so the short ones go first.
	slice.stable_sort_by(stories[:], proc(a, b: Story) -> bool {return len(a.scenes) < len(b.scenes)})

	trial := Trial {
		contract = contract,
		sandbox  = wrong.sandbox,
		stories  = stories[:],
		noticed  = make([]bool, count + 1),
		wrong    = make([]^Wrong_Text, count + 1),
		without  = without,
	}
	for &w in wrong_texts {
		trial.wrong[w.mistake] = &w
	}
	threads: [dynamic]^thread.Thread
	for _ in 0 ..< min(count, os.get_processor_core_count()) {
		append(&threads, thread.create_and_start_with_poly_data(&trial, try_mistakes))
	}
	for t in threads {
		thread.join(t)
	}
	if trial.lost != 0 {
		return complain("the database did not answer while mistake %d was tried, so nobody knows whether a story notices it", trial.lost)
	}
	for number in 1 ..= count {
		if w := trial.wrong[number]; w != nil && w.refused != "" {
			fmt.println(number, "refused", strings.join(strings.fields(w.refused), " "))
		} else if !trial.noticed[number] {
			is_reached := false
			for story in trial.stories {
				is_reached ||= comes_by(story, number)
			}
			fmt.println(number, "unnoticed" if is_reached else "unreached")
		}
	}
	return 0
}

// rehearse reads a story and runs it with no mistake switched on, first on the handlers and then on the
// copy. The copy has to answer what the handlers do. Then it is known which mistakes the story comes by, and
// how much more work the copy takes.
@(private = "file")
rehearse :: proc(app: ^App, wrong: ^Sandbox, path: string, without: Without) -> (story: Story, problem: string) {
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return story, fmt.aprintf("cannot read %s: %v", path, err)
	}
	scenes: [dynamic]Scene
	work: [dynamic]int // of the handlers, for each scene
	// A story comes by the mistakes of every query that it asks.
	asked_before := make(map[string]int)
	for _, query in app.queries {
		asked_before[query.name] += query.asked
	}
	// The two sandboxes take turns in the app. Each keeps the instances that it made.
	right: Sandbox
	for pass in 0 ..< 2 {
		if pass == 1 {
			right, app.sandbox = app.sandbox, wrong^
		}
		if app.adapter != nil {
			if problem = app.adapter.trying.empty(app); problem != "" {
				return story, fmt.aprintf("%s: the store cannot be emptied: %s", path, problem)
			}
		}
		rest := string(text)
		scene_number := 0
		for number := 1; rest != ""; number += 1 {
			row, _ := strings.split_lines_iterator(&rest)
			if row == "" || strings.has_prefix(row, "#") {
				continue
			}
			if pass == 0 {
				scene := Scene {
					at = fmt.aprintf("%s:%d", path, number),
				}
				if scene.told, problem = read_told(app, row); problem != "" {
					return story, fmt.aprintf("%s: %s", scene.at, problem)
				}
				append(&scenes, scene)
				if scene.told.route == nil {
					append(&work, 0)
					if problem = put_there(app, scene.told.wrote); problem != "" {
						return story, fmt.aprintf("%s: the store cannot take these rows: %s", scene.at, problem)
					}
					continue
				}
				first, got := retell(app, &scenes[len(scenes) - 1].told, scene.at)
				if got != scene.told.expected {
					return story, fmt.aprintf("%s: the handler itself answers something else\n  expected  %s\n  got       %s", scene.at, scene.told.expected, got)
				}
				append(&work, first.attempt.work)
				for left, mistake in without {
					// It comes by every step that ran.
					if left != nil && first.order != nil && left.route == first.route.number && left.part <= first.place {
						story.passed[mistake / 64] |= 1 << uint(mistake % 64)
					}
				}
				continue
			}
			scene := &scenes[scene_number]
			scene_number += 1
			if scene.told.route == nil {
				put_there(app, scene.told.wrote)
				continue
			}
			passed: Passed
			second, got := retell(app, &scene.told, scene.at, attempt = {limit = MOST_WORK_OF_A_COPY, passed = &passed})
			if second.attempt.work >= MOST_WORK_OF_A_COPY {
				return story, fmt.aprintf("%s: the copy with the mistakes in it takes more than %d times the work that a request may do. That is because of the copy, not because of the handler", scene.at, MOST_WORK_OF_A_COPY / WORK_LIMIT)
			}
			if got != scene.told.expected {
				return story, fmt.aprintf("%s: the copy with the mistakes in it answers something else, and none of them is switched on. That is a mistake in tools/mistakes and not in the handler\n  expected  %s\n  got       %s", scene.at, scene.told.expected, got)
			}
			scene.limit = max(WORK_LIMIT, WORK_LIMIT * second.attempt.work / max(work[scene_number - 1], 1))
			for bits, i in passed {
				story.passed[i] |= bits
			}
		}
	}
	wrong^, app.sandbox = app.sandbox, right
	story.scenes = scenes[:]
	asked := make(map[string]int)
	for _, query in app.queries {
		asked[query.name] += query.asked
	}
	for w in wrong_texts {
		if asked[w.name] > asked_before[w.name] {
			story.passed[w.mistake / 64] |= 1 << uint(w.mistake % 64)
		}
	}
	return
}

@(private = "file")
comes_by :: proc(story: Story, mistake: int) -> bool {
	return story.passed[mistake / 64] & (1 << uint(mistake % 64)) != 0
}

// try_mistakes is a thread with a store of its own, which every story empties before it runs. Its app has
// only the right queries. The database reads a wrong one when it is first asked, so that each thread reads
// only those that it tries, and not all of them.
@(private = "file")
try_mistakes :: proc(trial: ^Trial) {
	context.allocator = store_allocator()
	queries: [dynamic]^Query // the wrong ones it tried, which the adapter keeps until the app is closed
	defer {
		for query in queries {
			free(query)
		}
		delete(queries)
	}
	app := App {
		patience = PATIENCE_OF_A_MISTAKE,
	}
	if problem := open_to_try(&app, trial.contract, nil); problem != "" {
		panic(problem) // it has opened before
	}
	defer close(&app)
	app.sandbox = trial.sandbox
	app.sandbox.idle = {} // an instance belongs to one thread
	defer app.sandbox = {} // the others still use it
	// A session keeps the patience it had when it was made, so the usual one needs a store of its own.
	patient: App
	is_patient_open := false
	defer if is_patient_open {
		patient.sandbox = {}
		close(&patient)
	}
	for {
		mistake := 1 + sync.atomic_add(&trial.next, 1)
		if mistake >= len(trial.noticed) {
			return
		}
		query: ^Query
		if w := trial.wrong[mistake]; w != nil {
			if w.refused != "" {
				continue // nobody could make this mistake
			}
			query = new(Query)
			query^ = {
				key   = hash.fnv64a(transmute([]byte)w.text),
				name  = w.name,
				text  = w.text,
				wrong = mistake,
			}
			append(&queries, query)
		}
		for story in trial.stories {
			if !comes_by(story, mistake) {
				continue
			}
			// A session that waits in a transaction longer than the patience is ended as well, and then the
			// database did not answer. That says as little about the mistake.
			outcome, is_stopped := notices(&app, story, mistake, query, trial.without[mistake])
			if (outcome == .Other && is_stopped) || outcome == .Lost {
				if !is_patient_open {
					if problem := open_to_try(&patient, trial.contract, nil); problem != "" {
						panic(problem)
					}
					patient.sandbox = trial.sandbox
					patient.sandbox.idle = {}
					is_patient_open = true
				}
				// The adapter keeps what it made of a wrong query for the app that asked it.
				again: ^Query
				if query != nil {
					again = new(Query)
					again^ = {
						key   = query.key,
						name  = query.name,
						text  = query.text,
						wrong = query.wrong,
					}
					append(&queries, again)
				}
				outcome, _ = notices(&patient, story, mistake, again, trial.without[mistake])
			}
			switch outcome {
			case .Same:
				continue
			case .Other:
				trial.noticed[mistake] = true
			case .Lost:
				trial.lost = mistake
			}
			break
		}
	}
}

// notices runs a story with a mistake switched on, until something is not as it should be. A crash and a loop
// that never ends are not as it should be either. The rows move on by what the copy wrote and not by what the
// story says, or a wrong write behind a "?" would be put right. It also says whether the request that came out
// otherwise failed after the patience of the app, so that the database may have stopped one of its questions.
@(private = "file")
notices :: proc(app: ^App, story: Story, mistake: int, query: ^Query, without: ^Left_Out) -> (outcome: Outcome, is_stopped: bool) {
	if app.adapter != nil {
		if problem := app.adapter.trying.empty(app); problem != "" {
			panic(problem)
		}
	}
	scratch: Memory
	defer free_memory(&scratch)
	for scene in story.scenes {
		context.allocator = allocator_of(&scratch)
		context.temp_allocator = context.allocator
		told := scene.told
		if told.route == nil {
			if problem := put_there(app, told.wrote); problem != "" {
				panic(problem)
			}
			continue
		}
		told.route = &app.routes[told.route.number]
		started := time.tick_now()
		t, got := retell(app, &told, scene.at, attempt = {mistake = mistake, limit = scene.limit, query = query, without = without})
		if t.out.status == 503 {
			return .Lost, false // no story expects that
		}
		if got != told.expected {
			return .Other, app.adapter != nil && t.out.status == 500 && time.tick_since(started) >= app.patience
		}
		empty_memory(&scratch)
	}
	return .Same, false
}

@(private = "file")
Outcome :: enum {
	Same, // as the story says
	Other,
	Lost, // the database did not answer, which says nothing about the mistake
}

// read_wrong_texts reads the folder that tools/mistakes writes. An app without queries has none.
@(private = "file")
read_wrong_texts :: proc(dir: string, count: int) -> (texts: []Wrong_Text, problem: string) {
	if !os.exists(dir) {
		return
	}
	files, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return nil, fmt.aprintf("cannot read %s: %v", dir, err)
	}
	list := make([dynamic]Wrong_Text, 0, len(files))
	for file in files {
		number_text, _, name := strings.partition(file.name, " ")
		number, ok := strconv.parse_int(number_text, 10)
		if !ok || number < 1 || number > count || name == "" {
			return nil, fmt.aprintf("%s/%s: the name of a wrong query is its number and the name of the right one", dir, file.name)
		}
		text, read_err := os.read_entire_file(fmt.aprintf("%s/%s", dir, file.name), context.allocator)
		if read_err != nil {
			return nil, fmt.aprintf("cannot read %s/%s: %v", dir, file.name, read_err)
		}
		append(&list, Wrong_Text{mistake = number, name = name, text = string(text)})
	}
	return list[:], ""
}

// read_left_out reads which step each of the last mistakes leaves out: its number, the operation and the step, with tabs
// between them.
@(private = "file")
read_left_out :: proc(app: ^App, path: string, count: int) -> (without: Without, problem: string) {
	without = make(Without, count + 1)
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return without, fmt.aprintf("cannot read %s: %v", path, err)
	}
	rest := string(text)
	next: for line in strings.split_lines_iterator(&rest) {
		columns := strings.split(line, "\t")
		number, ok := strconv.parse_int(columns[0], 10)
		if ok && number > 0 && number <= count && len(columns) == 3 {
			for &r in app.routes {
				for part, i in r.order {
					if r.pattern == columns[1] && part.route != &r && part.route.pattern[len(STEP):] == columns[2] {
						without[number] = new_clone(Left_Out{r.number, i})
						continue next
					}
				}
			}
		}
		return without, fmt.aprintf("%s: the contract has no such step: %s", path, line)
	}
	return
}

// with_wrong_queries is the contract of the app, with every wrong query besides the right ones. Two mistakes
// can make the same text, and then they share it.
@(private = "file")
with_wrong_queries :: proc(app: ^App) {
	contract_of_the_app(app)
	for w in wrong_texts {
		key := hash.fnv64a(transmute([]byte)w.text)
		if key not_in app.queries {
			query := new(Query, app.memory)
			query^ = {
				key   = key,
				name  = w.name,
				text  = w.text,
				wrong = w.mistake,
			}
			app.queries[key] = query
		}
	}
}
