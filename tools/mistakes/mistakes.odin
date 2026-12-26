// mistakes writes a copy of the handlers of an app that has every small mistake in it that somebody could
// make in one place. Each mistake has a number and does nothing until the program that runs the copy switches
// it on. ./check tries the stories on each, to find the ones that no story notices.
//
//	mistakes <app> <dir> [number ...]     the numbers are mistakes to leave out of the copy
//
// It prints a line for each mistake, counted from 1, with four columns and a tab between them:
//
//	apps/notes/notes.odin	15	notes_list	`len(found) < limit` is `len(found) <= limit`, the second of 2
//
// The mistakes in the queries of the app come after those of its handlers. Each wrong query is a file of its
// own in <dir>/wrong_queries, and the name of the query stands where the handler does:
//
//	apps/shop/queries/orders.sql	14	orders.sql	`limit $5` is left out
//
// The steps come last: each operation does without each of its steps once. Nothing in the copy changes for that,
// because the program leaves the step out. <dir>/left_out.tsv tells it which one each number means:
//
//	apps/teams/contract.gen.odin	58	team_notes_list	`member` does not run before GET /teams/:team/notes
//
// Lines of the copy have the same numbers as in the app. Not made are mistakes that another one covers: who
// notices that a condition is always true and that it is always false also notices that it is turned around.
// Nor are mistakes in what a handler writes with core:log, which is no part of any answer, or in runik.wait,
// which a story does not do.
package mistakes

import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

Mistake :: struct {
	file:    string,
	line:    int,
	handler: string,
	what:    string,
}

// Insert is a piece of text that goes into a file. Where several go into the same place, those that close
// come before those that open, so that what is inside of another one stays inside.
Insert :: struct {
	at, order: int,
	text:      string,
}

Copy :: struct {
	left_out:  []int, // numbers of mistakes that somebody does not want
	mistakes:  [dynamic]Mistake,
	constants: map[string]^ast.Expr, // of the app, and of the handler it is in
	// The file it is in.
	file:      string,
	source:    string,
	find:      string, // how this file calls runik.find
	log:       string, // how it calls core:log, if it does
	wait:      string, // how it calls runik.wait
	handler:   string,
	inserts:   [dynamic]Insert,
	// A condition that is made always true and always false needs no mistake that turns it around.
	decided:   ^ast.Expr,
}

// The copy calls the framework by this name, whatever the file itself calls it.
FRAMEWORK :: "runik_mistakes"

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("usage: mistakes <app> <dir> [number ...]")
		os.exit(2)
	}
	app, dir := os.args[1], os.args[2]
	left_out: [dynamic]int
	for text in os.args[3:] {
		number, _ := strconv.parse_int(text)
		append(&left_out, number)
	}

	infos, err := os.read_all_directory_by_path(app, context.allocator)
	if err != nil {
		fail("cannot read %s: %v", app, err)
	}
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	c := Copy {
		left_out = left_out[:],
	}
	files: [dynamic]^ast.File
	framework: string // the path it has in an import
	for info in infos {
		if !strings.has_suffix(info.name, ".odin") {
			continue
		}
		file := parse(fmt.aprintf("%s/%s", app, info.name))
		append(&files, file)
		if path, _ := framework_in(file); path != "" {
			framework = path
		}
		for decl in file.decls {
			if value, ok := decl.derived.(^ast.Value_Decl); ok {
				know_constants(&c, value)
			}
		}
	}

	for file in files {
		text := file.src
		if !strings.has_suffix(file.fullpath, ".gen.odin") {
			text = with_mistakes(&c, file, framework)
		}
		name := file.fullpath[strings.last_index_byte(file.fullpath, '/') + 1:]
		if write_err := os.write_entire_file(fmt.aprintf("%s/%s", dir, name), text); write_err != nil {
			fail("cannot write to %s: %v", dir, write_err)
		}
	}
	add_queries(&c, app, dir)
	add_steps(&c, files[:], dir)
	copy_pages(app, dir)
	print_mistakes(c.mistakes[:])
}

// add_steps reads in the generated contract which steps run around each operation.
add_steps :: proc(c: ^Copy, files: []^ast.File, dir: string) {
	left_out := strings.builder_make()
	for file in files {
		if !strings.has_suffix(file.fullpath, "/contract.gen.odin") {
			continue
		}
		c.file, c.source = file.fullpath, file.src
		for decl in file.decls {
			value, is_value := decl.derived.(^ast.Value_Decl)
			if !is_value || len(value.values) != 1 {
				continue
			}
			procedure, is_proc := value.values[0].derived.(^ast.Proc_Lit)
			if !is_proc || procedure.body == nil {
				continue
			}
			for stmt in procedure.body.derived.(^ast.Block_Stmt).stmts {
				if line, is_line := stmt.derived.(^ast.Expr_Stmt); is_line {
					if call, is_call := line.expr.derived.(^ast.Call_Expr); is_call && len(call.args) > 4 {
						add_steps_of(c, call, &left_out)
					}
				}
			}
		}
	}
	if err := os.write_entire_file(fmt.aprintf("%s/left_out.tsv", dir), left_out.buf[:]); err != nil {
		fail("cannot write to %s: %v", dir, err)
	}
}

// add_steps_of reads `before = {"member"}` in runik.route(app, "GET /notes", Notes_List, notes_list, before = {"member"}).
add_steps_of :: proc(c: ^Copy, call: ^ast.Call_Expr, left_out: ^strings.Builder) {
	pattern := strings.trim(text_of(c, call.args[1]), `"`)
	for arg in call.args[4:] {
		named, is_named := arg.derived.(^ast.Field_Value)
		if !is_named {
			continue
		}
		when_it_runs := text_of(c, named.field)
		steps, is_list := named.value.derived.(^ast.Comp_Lit)
		if !is_list || (when_it_runs != "before" && when_it_runs != "after") {
			continue
		}
		for step in steps.elems {
			name := strings.trim(text_of(c, step), `"`)
			append(&c.mistakes, Mistake{c.file, call.pos.line, text_of(c, call.args[3]), fmt.aprintf("`%s` does not run %s %s", name, when_it_runs, pattern)})
			fmt.sbprintfln(left_out, "%d\t%s\t%s", len(c.mistakes), pattern, name)
		}
	}
}

// copy_pages gives the copy the pages of the app as they are: a story shows each of them whole.
copy_pages :: proc(app, dir: string) {
	from, to := fmt.aprintf("%s/pages", app), fmt.aprintf("%s/pages", dir)
	if !os.exists(from) {
		return
	}
	if err := os.copy_directory_all(to, from); err != nil {
		fail("cannot copy %s to %s: %v", from, to, err)
	}
}

fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprintfln(format, ..args)
	os.exit(1)
}

parse :: proc(path: string) -> ^ast.File {
	source, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fail("cannot read %s: %v", path, err)
	}
	file := ast.new(ast.File, tokenizer.Pos{}, tokenizer.Pos{})
	file.pkg = ast.new(ast.Package, tokenizer.Pos{}, tokenizer.Pos{})
	file.src = string(source)
	file.fullpath = path
	p := parser.default_parser()
	if !parser.parse_file(&p, file) || file.syntax_error_count > 0 {
		os.exit(1)
	}
	return file
}

framework_in :: proc(file: ^ast.File) -> (path, name: string) {
	for decl in file.decls {
		if d, ok := decl.derived.(^ast.Import_Decl); ok {
			text := strings.trim(d.relpath.text, `"`)
			if strings.has_suffix(text, "/runik") {
				return text, d.name.text if d.name.text != "" else "runik"
			}
		}
	}
	return
}

// print_mistakes tells apart those that look the same, because somebody may have to write one of them down.
print_mistakes :: proc(mistakes: []Mistake) {
	ORDER := []string{"first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"}
	for m, i in mistakes {
		before, all := 0, 0
		for other, j in mistakes {
			if other.handler == m.handler && other.what == m.what {
				before += int(j < i)
				all += 1
			}
		}
		fmt.printf("%s\t%d\t%s\t%s", m.file, m.line, m.handler, m.what)
		switch {
		case all == 1:
			fmt.println()
		case before < len(ORDER):
			fmt.printfln(", the %s of %d", ORDER[before], all)
		case:
			fmt.printfln(", number %d of %d", before + 1, all)
		}
	}
}

with_mistakes :: proc(c: ^Copy, file: ^ast.File, framework: string) -> string {
	c.file, c.source = file.fullpath, file.src
	_, name := framework_in(file)
	c.find = fmt.aprintf("%s.find", name)
	c.wait = fmt.aprintf("%s.wait", name)
	c.log = ""
	for decl in file.decls {
		if d, ok := decl.derived.(^ast.Import_Decl); ok && d.relpath.text == `"core:log"` {
			c.log = d.name.text if d.name.text != "" else "log"
		}
	}
	clear(&c.inserts)
	for decl in file.decls {
		value, is_value := decl.derived.(^ast.Value_Decl)
		if !is_value || len(value.values) != 1 {
			continue
		}
		if procedure, is_procedure := value.values[0].derived.(^ast.Proc_Lit); is_procedure {
			c.handler = text_of(c, value.names[0])
			known := c.constants
			c.constants = {}
			for known_name, constant in known {
				c.constants[known_name] = constant
			}
			statement(c, procedure.body)
			c.constants = known
		}
	}

	slice.stable_sort_by(c.inserts[:], proc(a, b: Insert) -> bool {
		return a.at < b.at if a.at != b.at else a.order < b.order
	})
	b := strings.builder_make()
	package_name := file.pkg_token.pos.offset + len(file.pkg_token.text)
	done := package_name + strings.index(file.src[package_name:], file.pkg_name) + len(file.pkg_name)
	strings.write_string(&b, file.src[:done])
	fmt.sbprintf(&b, `; import %s "%s"`, FRAMEWORK, framework)
	for insert in c.inserts {
		strings.write_string(&b, file.src[done:insert.at])
		strings.write_string(&b, insert.text)
		done = insert.at
	}
	strings.write_string(&b, file.src[done:])
	return strings.to_string(b)
}

know_constants :: proc(c: ^Copy, decl: ^ast.Value_Decl) {
	if decl.is_mutable || len(decl.names) != len(decl.values) {
		return
	}
	for name, i in decl.names {
		if ident, ok := name.derived.(^ast.Ident); ok {
			c.constants[ident.name] = decl.values[i]
		}
	}
}

text_of :: proc(c: ^Copy, node: ^ast.Node) -> string {
	return c.source[node.pos.offset:node.end.offset]
}

// add takes down a mistake and gives the call that asks whether it is switched on.
add :: proc(c: ^Copy, node: ^ast.Node, format: string, args: ..any) -> (call: string, is_wanted: bool) {
	what := strings.join(strings.fields(fmt.aprintf(format, ..args)), " ") // in one line
	append(&c.mistakes, Mistake{c.file, node.pos.line, c.handler, what})
	number := len(c.mistakes)
	return fmt.aprintf("%s.mistake(%d)", FRAMEWORK, number), !slice.contains(c.left_out, number)
}

// wrap puts text around a node. What is wrapped later goes inside.
wrap :: proc(c: ^Copy, node: ^ast.Node, before, after: string) {
	depth := 1 + len(c.inserts)
	append(&c.inserts, Insert{node.pos.offset, depth, before}, Insert{node.end.offset, -depth, after})
}

instead :: proc(c: ^Copy, node: ^ast.Node, wrong: string, format: string, args: ..any) {
	if call, is_wanted := add(c, node, format, ..args); is_wanted {
		wrap(c, node, fmt.aprintf("(%s ? (%s) : (", call, wrong), "))")
	}
}

statement :: proc(c: ^Copy, node: ^ast.Stmt) {
	if node == nil {
		return
	}
	leave_out :: proc(c: ^Copy, node: ^ast.Stmt) {
		if call, is_wanted := add(c, node, "`%s` is left out", text_of(c, node)); is_wanted {
			wrap(c, node, fmt.aprintf("if !%s {{ ", call), " }")
		}
	}
	// A statement in the head of an `if`, `for` or `switch` cannot be left out.
	head :: proc(c: ^Copy, node: ^ast.Stmt) {
		if node == nil {
			return
		}
		#partial switch n in node.derived {
		case ^ast.Value_Decl:
			expressions(c, n.values)
		case ^ast.Assign_Stmt:
			expressions(c, n.rhs)
		}
	}

	#partial switch n in node.derived {
	case ^ast.Block_Stmt:
		before := len(c.mistakes)
		for inner in n.stmts {
			statement(c, inner)
		}
		if len(c.mistakes) == before {
			stop_in_block(c, n)
		}
	case ^ast.Expr_Stmt:
		// A line of the log is no part of an answer, so no story could notice a mistake in it.
		if call, is_call := n.expr.derived.(^ast.Call_Expr); is_call && c.log != "" && strings.has_prefix(text_of(c, call.expr), fmt.tprintf("%s.", c.log)) {
			break
		}
		// The time of a story does not move, so no story could notice that a wait is another one.
		if call, is_call := n.expr.derived.(^ast.Call_Expr); is_call && text_of(c, call.expr) == c.wait {
			break
		}
		leave_out(c, node)
		if checked, ok := n.expr.derived.(^ast.Or_Return_Expr); ok { // without `or_return` nothing would be left
			expression(c, checked.expr)
		} else {
			expression(c, n.expr)
		}
	case ^ast.Defer_Stmt:
		statement(c, n.stmt)
	case ^ast.Assign_Stmt:
		// Who notices that a failure goes nowhere also notices that nobody asked.
		if _, is_checked := n.rhs[0].derived.(^ast.Or_Return_Expr); !is_checked || len(n.rhs) > 1 {
			leave_out(c, node)
		}
		expressions(c, n.lhs)
		expressions(c, n.rhs)
	case ^ast.Value_Decl:
		if n.is_mutable {
			expressions(c, n.values)
			break
		}
		// A constant cannot change while the program runs. A mistake in one is made where it is used.
		know_constants(c, n)
		for value in n.values {
			if procedure, ok := value.derived.(^ast.Proc_Lit); ok {
				statement(c, procedure.body)
			}
		}
	case ^ast.If_Stmt:
		head(c, n.init)
		condition(c, n.cond)
		statement(c, n.body)
		statement(c, n.else_stmt)
	case ^ast.For_Stmt:
		head(c, n.init)
		condition(c, n.cond)
		head(c, n.post)
		statement(c, n.body)
	case ^ast.Range_Stmt:
		expression(c, n.expr)
		statement(c, n.body)
	case ^ast.Return_Stmt:
		expressions(c, n.results)
	case ^ast.Branch_Stmt:
		if n.tok.kind == .Fallthrough { // has to stand at the end of its case
			break
		}
		if n.label == nil {
			n.end.offset = n.pos.offset + len(n.tok.text)
		}
		leave_out(c, node)
	case ^ast.Switch_Stmt:
		head(c, n.init)
		expression(c, n.cond)
		for clause in n.body.derived.(^ast.Block_Stmt).stmts {
			if n.cond == nil { // otherwise these are constants
				for choice in clause.derived.(^ast.Case_Clause).list {
					condition(c, choice)
				}
			}
			statement(c, clause)
		}
	case ^ast.Type_Switch_Stmt:
		for clause in n.body.derived.(^ast.Block_Stmt).stmts {
			statement(c, clause)
		}
	case ^ast.Case_Clause:
		before := len(c.mistakes)
		for inner in n.body {
			statement(c, inner)
		}
		if len(c.mistakes) == before {
			head := strings.join(strings.fields(c.source[n.case_pos.offset:n.terminator.pos.offset + 1]), " ")
			if call, is_wanted := add(c, node, "no story goes into `%s`", head); is_wanted {
				append(&c.inserts, Insert{n.terminator.pos.offset + 1, 0, stop(call)})
			}
		}
	}
}

// A block with nothing in it to make wrong gets a mistake that stops the program where it begins. Every story
// that gets there notices that one, so what is left to say is that no story gets there. The copy keeps its lines.
stop :: proc(call: string) -> string {
	return fmt.aprintf(` if %s {{ panic("a mistake") }};`, call)
}

stop_in_block :: proc(c: ^Copy, block: ^ast.Block_Stmt) {
	// `if x do y` has no braces, so it gets them: `if x { if mistake(n) { panic() }; if true do y }`.
	at := block.open.offset + 1
	if block.uses_do {
		at = strings.last_index(c.source[:block.pos.offset], "do")
	}
	line_start := strings.last_index_byte(c.source[:at], '\n') + 1
	head := strings.trim_space(c.source[line_start:at + 2 if block.uses_do else at])
	if name, is_procedure, _ := strings.partition(head, " :: proc"); is_procedure != "" {
		head = fmt.aprintf("%s :: proc", name) // its parameters say nothing here
	}
	call, is_wanted := add(c, block, "no story goes into `%s`", head)
	if !is_wanted {
		return
	}
	if block.uses_do {
		depth := 1 + len(c.inserts)
		append(&c.inserts, Insert{at, depth, fmt.aprintf("{{%s if true ", stop(call))}, Insert{block.end.offset, -depth, " }"})
	} else {
		append(&c.inserts, Insert{at, 0, stop(call)})
	}
}

// condition makes something that decides always true and always false, unless a mistake inside of it would
// be noticed by even less. For `a < b` that is `a <= b`, and for `a && b` it is `a`.
condition :: proc(c: ^Copy, node: ^ast.Expr) {
	if node == nil {
		return
	}
	inner := node
	for {
		parens, ok := inner.derived.(^ast.Paren_Expr)
		if !ok {
			break
		}
		inner = parens.expr
	}
	can_be_true, can_be_false := true, true
	if binary, ok := inner.derived.(^ast.Binary_Expr); ok {
		#partial switch binary.op.kind {
		case .Lt, .Gt, .Cmp_And:
			can_be_true = false
		case .Lt_Eq, .Gt_Eq, .Cmp_Or:
			can_be_false = false
		}
	}
	if can_be_true {
		if call, is_wanted := add(c, node, "`%s` is always true", text_of(c, node)); is_wanted {
			wrap(c, node, fmt.aprintf("(%s || (", call), "))")
		}
	}
	if can_be_false {
		if call, is_wanted := add(c, node, "`%s` is always false", text_of(c, node)); is_wanted {
			wrap(c, node, fmt.aprintf("(!%s && (", call), "))")
		}
	}
	c.decided = inner
	expression(c, node)
}

expressions :: proc(c: ^Copy, nodes: []^ast.Expr) {
	for node in nodes {
		expression(c, node)
	}
}

expression :: proc(c: ^Copy, node: ^ast.Expr) {
	if node == nil {
		return
	}
	#partial switch n in node.derived {
	case ^ast.Binary_Expr:
		binary(c, n)
	case ^ast.Unary_Expr:
		if n.op.kind == .Not && node != c.decided {
			instead(c, node, text_of(c, n.expr), "`%s` is `%s`", text_of(c, node), text_of(c, n.expr))
		}
		if n.op.kind != .And {
			expression(c, n.expr)
		}
	case ^ast.Or_Else_Expr:
		value := text_of(c, n.y)
		maybe, is_maybe := n.x.derived.(^ast.Type_Assertion)
		_, has_no_type := n.y.derived.(^ast.Implicit_Selector_Expr)
		if is_maybe && strings.has_suffix(text_of(c, maybe), "?") {
			if call, is_wanted := add(c, node, "`%s` is always `%s`", text_of(c, node), value); is_wanted {
				wrap(c, maybe.expr, fmt.aprintf("%s.forget(%s, ", FRAMEWORK, call), ")")
			}
		} else if !has_no_type {
			instead(c, node, value, "`%s` is always `%s`", text_of(c, node), value)
		}
		expression(c, n.x)
		expression(c, n.y)
	case ^ast.Or_Return_Expr:
		if call, is_wanted := add(c, node, "the `or_return` after `%s` is left out", text_of(c, n.expr)); is_wanted {
			wrap(c, n.expr, fmt.aprintf("%s.ignore(%s, ", FRAMEWORK, call), ")")
		}
		expression(c, n.expr)
	case ^ast.Or_Branch_Expr:
		expression(c, n.expr)
	case ^ast.Type_Assertion:
		expression(c, n.expr)
	case ^ast.Basic_Lit:
		number(c, node, 1)
	case ^ast.Ident:
		if n.name == "true" || n.name == "false" {
			other := "false" if n.name == "true" else "true"
			instead(c, node, other, "`%s` is `%s`", n.name, other)
		}
		number(c, node, 1)
	case ^ast.Paren_Expr:
		expression(c, n.expr)
	case ^ast.Call_Expr:
		call(c, n)
	case ^ast.Comp_Lit:
		for element in n.elems {
			if field, has_name := element.derived.(^ast.Field_Value); has_name {
				expression(c, field.value)
			} else {
				expression(c, element)
			}
		}
	case ^ast.Index_Expr:
		expression(c, n.expr)
		expression(c, n.index)
	case ^ast.Slice_Expr:
		expression(c, n.expr)
		expression(c, n.low)
		expression(c, n.high)
	case ^ast.Ternary_If_Expr:
		condition(c, n.cond)
		expression(c, n.x)
		expression(c, n.y)
	case ^ast.Selector_Expr:
		expression(c, n.expr)
	case ^ast.Proc_Lit:
		statement(c, n.body)
	}
}

// call leaves out what a find takes besides the table and the field. The value still has to be there for
// the compiler, so each becomes what it is when nobody gives it.
call :: proc(c: ^Copy, node: ^ast.Call_Expr) {
	is_find := text_of(c, node.expr) == c.find
	for argument in node.args {
		named, has_name := argument.derived.(^ast.Field_Value)
		if !has_name {
			expression(c, argument)
			continue
		}
		if is_find {
			missing: string
			switch text_of(c, named.field) {
			case "limit":
				missing = "max(int)"
			case "after":
				missing = "0"
			case "newest":
				missing = "false"
			}
			if missing != "" && missing != text_of(c, named.value) {
				instead(c, named.value, missing, "`%s` is left out", text_of(c, named))
			}
			if missing == "false" && text_of(c, named.value) == "true" {
				continue // that would be the same mistake
			}
		}
		expression(c, named.value)
	}
}

binary :: proc(c: ^Copy, node: ^ast.Binary_Expr) {
	left, right := text_of(c, node.left), text_of(c, node.right)
	other: string
	// `x < 4` would be the same mistake as `x <= 3`, which is there already. So the number in `x < 3` becomes
	// 2 and not 4, and the one in `3 > x` too.
	left_step, right_step := 1, 1
	#partial switch node.op.kind {
	case .Lt:
		other, right_step = "<=", -1
	case .Lt_Eq:
		other, left_step = "<", -1
	case .Gt:
		other, left_step = ">=", -1
	case .Gt_Eq:
		other, right_step = ">", -1
	case .Range_Half, .Range_Full:
		// Nothing decides between `..<` and `..=` while the program runs, so the end moves instead.
		range, end := "..=", fmt.aprintf("(%s) + 1", right)
		if node.op.kind == .Range_Full {
			range, end = "..<", fmt.aprintf("(%s) - 1", right)
		}
		instead(c, node.right, end, "`%s` is `%s %s %s`", text_of(c, node), left, range, right)
		right_step = 0
	case .Cmp_Eq:
		other = "!=" if node != c.decided else ""
	case .Not_Eq:
		other = "==" if node != c.decided else ""
	case .In:
		other = "not_in" if node != c.decided else ""
	case .Not_In:
		other = "in" if node != c.decided else ""
	case .Add:
		other = "-" if !is_text(node.left) && !is_text(node.right) else ""
	case .Sub:
		other = "+"
	case .Mul:
		other = "/"
	case .Quo:
		other = "*"
	case .Cmp_And, .Cmp_Or:
		instead(c, node, left, "`%s` is left out", right)
		instead(c, node, right, "`%s` is left out", left)
	}
	if other != "" {
		wrong := fmt.aprintf("%s %s %s", left, other, right)
		instead(c, node, wrong, "`%s` is `%s`", text_of(c, node), wrong)
	}

	operand :: proc(c: ^Copy, node: ^ast.Expr, step: int) {
		#partial switch n in node.derived {
		case ^ast.Basic_Lit, ^ast.Ident:
			if is_number(c, node) {
				number(c, node, step)
				return
			}
		case ^ast.Unary_Expr:
			if n.op.kind == .Sub { // -5 becomes one higher when 5 becomes one lower
				operand(c, n.expr, -step)
				return
			}
		}
		expression(c, node)
	}
	operand(c, node.left, left_step)
	operand(c, node.right, right_step)
}

// is_number tells whether something is a number that is known before the program runs.
is_number :: proc(c: ^Copy, node: ^ast.Expr) -> bool {
	#partial switch n in node.derived {
	case ^ast.Basic_Lit:
		return n.tok.kind == .Integer || n.tok.kind == .Float
	case ^ast.Ident:
		value, is_constant := c.constants[n.name]
		return is_constant && is_number(c, value)
	case ^ast.Paren_Expr:
		return is_number(c, n.expr)
	case ^ast.Unary_Expr:
		return is_number(c, n.expr)
	case ^ast.Binary_Expr:
		return is_number(c, n.left) && is_number(c, n.right)
	}
	return false
}

// is_text tells whether + puts two texts together, which only works for constants.
is_text :: proc(node: ^ast.Expr) -> bool {
	#partial switch n in node.derived {
	case ^ast.Basic_Lit:
		return n.tok.kind == .String
	case ^ast.Binary_Expr:
		return is_text(n.left) || is_text(n.right)
	case ^ast.Paren_Expr:
		return is_text(n.expr)
	}
	return false
}

// number makes a number one higher or one lower, also one with a name or with a point in it.
number :: proc(c: ^Copy, node: ^ast.Expr, step: int) {
	if step == 0 || !is_number(c, node) {
		return
	}
	text := text_of(c, node)
	wrong := fmt.aprintf("%s %s 1", text, "+" if step > 0 else "-")
	if value, ok := strconv.parse_int(text); ok {
		wrong = fmt.aprint(value + step)
	}
	instead(c, node, wrong, "`%s` is `%s`", text, wrong)
}
