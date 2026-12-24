#+build !freestanding
package hetianxia

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"

// ./check wants to know which mistakes in a handler no story would notice. tools/mistakes writes a copy of
// the handlers that has them all in it, counted from 1. This runs the stories on that copy, with one mistake
// switched on at a time.

// The copy asks at every place whether a mistake is switched on, and the compiler makes it less fast. For
// most requests it takes up to 5 times the work of the handler, and 31 times in a loop that only calculates.
@(private = "file")
MOST_WORK_OF_A_COPY :: 100 * WORK_LIMIT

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

@(private = "file")
Trial :: struct {
	contract: proc(app: ^App),
	sandbox:  Sandbox,
	stories:  []Story,
	noticed:  []bool, // of each mistake
	next:     int,
}

// caught prints the number of every mistake that no story notices, and whether a story gets to it at all.
@(private)
caught :: proc(contract: proc(app: ^App), module_path, count_text, dir: string) -> (exit_code: int) {
	complain :: proc(format: string, args: ..any) -> int {
		fmt.eprintfln(format, ..args)
		return 1
	}
	count, _ := strconv.parse_int(count_text)
	if count >= MOST_MISTAKES {
		return complain("there are %d mistakes to try, and %d is the most", count, MOST_MISTAKES - 1)
	}
	module, err := os.read_entire_file(module_path, context.allocator)
	if err != nil {
		return complain("cannot read %s: %v", module_path, err)
	}
	right, wrong: App
	if problem := open(&right, contract, module = module_inside()); problem != "" {
		return complain("%s", problem)
	}
	if problem := open(&wrong, contract, module = module); problem != "" {
		return complain("the handlers with mistakes in them do not open: %s", problem)
	}

	files, dir_err := os.read_all_directory_by_path(dir, context.allocator)
	if dir_err != nil {
		return complain("cannot read %s: %v", dir, dir_err)
	}
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	stories: [dynamic]Story
	for file in files {
		if strings.has_suffix(file.name, ".tsv") {
			story, problem := rehearse(&right, &wrong, fmt.aprintf("%s/%s", dir, file.name))
			if problem != "" {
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
	}
	threads: [dynamic]^thread.Thread
	for _ in 0 ..< min(count, os.get_processor_core_count()) {
		append(&threads, thread.create_and_start_with_poly_data(&trial, try_mistakes))
	}
	for t in threads {
		thread.join(t)
	}
	for number in 1 ..= count {
		if !trial.noticed[number] {
			is_reached := false
			for story in trial.stories {
				is_reached ||= comes_by(story, number)
			}
			fmt.println(number, "unnoticed" if is_reached else "unreached")
		}
	}
	return 0
}

// rehearse reads a story and runs it with no mistake switched on. The copy has to answer what the handlers
// do. Then it is known which mistakes the story comes by, and how much more work the copy takes.
@(private = "file")
rehearse :: proc(right, wrong: ^App, path: string) -> (story: Story, problem: string) {
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return story, fmt.aprintf("cannot read %s: %v", path, err)
	}
	empty(right)
	empty(wrong)
	scenes: [dynamic]Scene
	rest := string(text)
	for number := 1; rest != ""; number += 1 {
		row, _ := strings.split_lines_iterator(&rest)
		if row == "" || strings.has_prefix(row, "#") {
			continue
		}
		scene := Scene {
			at = fmt.aprintf("%s:%d", path, number),
		}
		if scene.told, problem = read_told(right, row); problem != "" {
			return story, fmt.aprintf("%s: %s", scene.at, problem)
		}

		first := turn_of(right, scene, {})
		if got := retell(&first, scene.told); got != scene.told.expected {
			return story, fmt.aprintf("%s: the handler itself answers something else\n  expected  %s\n  got       %s", scene.at, scene.told.expected, got)
		}
		apply(right, first.effects[:])
		passed: Passed
		second := turn_of(wrong, scene, {limit = MOST_WORK_OF_A_COPY, passed = &passed})
		got := retell(&second, scene.told)
		if second.attempt.work >= MOST_WORK_OF_A_COPY {
			return story, fmt.aprintf("%s: the copy with the mistakes in it takes more than %d times the work that a request may do. That is because of the copy, not because of the handler", scene.at, MOST_WORK_OF_A_COPY / WORK_LIMIT)
		}
		if got != scene.told.expected {
			return story, fmt.aprintf("%s: the copy with the mistakes in it answers something else, and none of them is switched on. That is a mistake in tools/mistakes and not in the handler\n  expected  %s\n  got       %s", scene.at, scene.told.expected, got)
		}
		apply(wrong, second.effects[:])

		scene.limit = max(WORK_LIMIT, WORK_LIMIT * second.attempt.work / max(first.attempt.work, 1))
		for bits, i in passed {
			story.passed[i] |= bits
		}
		append(&scenes, scene)
	}
	story.scenes = scenes[:]
	return
}

@(private = "file")
turn_of :: proc(app: ^App, scene: Scene, attempt: Attempt) -> Turn {
	return {
		app     = app,
		route   = &app.routes[scene.told.route.number],
		now     = scene.told.line.now,
		at      = scene.at,
		input   = scene.told.line.input,
		attempt = attempt,
	}
}

@(private = "file")
comes_by :: proc(story: Story, mistake: int) -> bool {
	return story.passed[mistake / 64] & (1 << uint(mistake % 64)) != 0
}

@(private = "file")
try_mistakes :: proc(trial: ^Trial) {
	context.allocator = store_allocator()
	app: App
	if problem := open(&app, trial.contract); problem != "" {
		panic(problem) // it has opened twice before
	}
	app.sandbox = trial.sandbox
	app.sandbox.idle = {} // an instance belongs to one thread
	for {
		mistake := 1 + sync.atomic_add(&trial.next, 1)
		if mistake >= len(trial.noticed) {
			return
		}
		for story in trial.stories {
			if comes_by(story, mistake) && notices(&app, story, mistake) {
				trial.noticed[mistake] = true
				break
			}
		}
	}
}

// notices runs a story with a mistake switched on, until something is not as it should be. A crash and a loop
// that never ends are not as it should be either.
@(private = "file")
notices :: proc(app: ^App, story: Story, mistake: int) -> bool {
	empty(app)
	scratch: Memory
	defer free_memory(&scratch)
	for scene in story.scenes {
		context.allocator = allocator_of(&scratch)
		context.temp_allocator = context.allocator
		t := turn_of(app, scene, {mistake = mistake, limit = scene.limit})
		if retell(&t, scene.told) != scene.told.expected {
			return true
		}
		apply(app, t.effects[:]) // and not what the story says, or a wrong write behind a "?" would be put right
		empty_memory(&scratch)
	}
	return false
}
