// queries reads the handlers of an app and finds every query they ask: which operation asks it, where, and
// what $1, $2, ... are in the words of the handler. Nobody has to tell the framework: it is in the source,
// where the lint reads as well. ./check uses it twice, before and after the program of the app has said
// what each query does:
//
//	queries <app>                         print each pair of an operation and a query, as the command
//	                                      `queries` of the program takes them: "POST /orders/:id/pay\ttake_from_stock.sql"
//	queries <app> <described.json> <out>  write queries.txt from what the program said, and print what is wrong
package queries

import "core:encoding/json"
import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Asked is one place where a handler asks a query.
Asked :: struct {
	query:  string, // the name of its file, "take_from_stock.sql"
	route:  string, // the pattern of the operation, "POST /orders/:id/pay"
	asker:  string, // the procedure that asks it. No line: queries.txt changes only when a query does
	file:   string, // of that procedure, "apps/shop/shop.odin"
	line:   int,
	values: []string, // "$1 is order.lines"
}

// Described is what the program says about a pair.
Described :: struct {
	route:   string,
	query:   string,
	refused: string,
	touches: []struct {
		does:    string,
		table:   string,
		columns: []string,
	},
	remarks: []string,
}

// Made is where a procedure gives a name its value.
Made :: struct {
	text:  string, // as it is written: "after := input.after.? or_else 0"
	value: ^ast.Expr, // nil when there is none, as in `x: int`
	line:  int,
}

// Procedure is what one procedure knows of its names, while its queries are read.
Procedure :: struct {
	file:    ^ast.File,
	made:    map[string][dynamic]Made,
	changed: map[string][dynamic]int, // lines
	calls:   [dynamic]^ast.Call_Expr,
	inner:   [dynamic]^ast.Proc_Lit, // procedure literals inside, which have names of their own
}

Reader :: struct {
	app:       string,
	mark:      string, // how the database of the app writes a parameter: $ as in $1, or ? as in ?1
	routes:    map[string]string, // the type of the caps of an operation, and its pattern
	columns:   map[string][]string, // of each table
	constants: map[string]Made, // of the app
	imports:   map[string]string, // of the current file, name to path
	asked:     [dynamic]Asked,
	problems:  [dynamic]string,
}

main :: proc() {
	if len(os.args) != 2 && len(os.args) != 4 {
		fmt.eprintln("usage: queries <app> | queries <app> <described.json> <out>")
		os.exit(2)
	}
	r := Reader {
		app  = strings.trim_suffix(os.args[1], "/"),
		mark = "$",
	}
	if picked, err := os.read_entire_file(fmt.aprintf("%s/database.gen.odin", r.app), context.allocator); err == nil && strings.contains(string(picked), `/sqlite"`) {
		r.mark = "?"
	}
	read_contract(&r)
	read_handlers(&r)
	slice.sort_by(r.asked[:], proc(a, b: Asked) -> bool {
		if a.query != b.query {
			return a.query < b.query
		}
		return a.file < b.file || (a.file == b.file && a.line < b.line)
	})
	if len(os.args) == 2 {
		pairs: [dynamic]string
		for a in r.asked {
			pair := fmt.aprintf("%s\t%s", a.route, a.query)
			if !slice.contains(pairs[:], pair) {
				append(&pairs, pair)
			}
		}
		for pair in pairs {
			fmt.println(pair)
		}
	} else {
		write(&r, os.args[2], os.args[3])
	}
	for problem in r.problems {
		fmt.eprintln(problem)
	}
	os.exit(1 if len(r.problems) > 0 else 0)
}

// read_contract learns from contract.gen.odin which operation each type of caps belongs to, and the
// columns of every table.
read_contract :: proc(r: ^Reader) {
	file := parse(fmt.aprintf("%s/contract.gen.odin", r.app))
	rows: map[string][]string
	for decl in file.decls {
		value := decl.derived.(^ast.Value_Decl) or_continue
		if len(value.names) != 1 || len(value.values) != 1 {
			continue
		}
		name := value.names[0].derived.(^ast.Ident).name
		#partial switch v in value.values[0].derived {
		case ^ast.Struct_Type:
			fields: [dynamic]string
			for field in v.fields.list {
				for field_name in field.names {
					append(&fields, field_name.derived.(^ast.Ident).name)
				}
			}
			rows[name] = fields[:]
		case ^ast.Proc_Lit:
			if name != "contract" {
				continue
			}
			for stmt in v.body.derived.(^ast.Block_Stmt).stmts {
				call := (stmt.derived.(^ast.Expr_Stmt) or_continue).expr.derived.(^ast.Call_Expr) or_continue
				word := (call.expr.derived.(^ast.Selector_Expr) or_continue).field.name
				if len(call.args) < 3 {
					continue
				}
				text := strings.trim(source_of(file, call.args[1]), `"`)
				type := source_of(file, call.args[2])
				switch word {
				case "route", "step":
					r.routes[fmt.aprintf("%s_Caps", type)] = text
				case "table":
					r.columns[text] = rows[type]
				}
			}
		}
	}
}

read_handlers :: proc(r: ^Reader) {
	infos, err := os.read_all_directory_by_path(r.app, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", r.app, err)
		os.exit(1)
	}
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	files: [dynamic]^ast.File
	for info in infos {
		if strings.has_suffix(info.name, ".odin") && !strings.has_suffix(info.name, ".gen.odin") {
			append(&files, parse(fmt.aprintf("%s/%s", r.app, info.name)))
		}
	}
	// A constant of the app says more than its name: DAY :: 24 * 60 * 60 * 1_000_000.
	for file in files {
		for decl in file.decls {
			value := decl.derived.(^ast.Value_Decl) or_continue
			if value.is_mutable || len(value.names) != 1 || len(value.values) != 1 {
				continue
			}
			#partial switch _ in value.values[0].derived {
			case ^ast.Basic_Lit, ^ast.Binary_Expr, ^ast.Unary_Expr, ^ast.Paren_Expr:
				name := value.names[0].derived.(^ast.Ident).name
				r.constants[name] = {one_line(source_of(file, value)), value.values[0], value.pos.line}
			}
		}
	}
	for file in files {
		clear(&r.imports)
		for decl in file.decls {
			#partial switch d in decl.derived {
			case ^ast.Import_Decl:
				path := strings.trim(d.relpath.text, `"`)
				r.imports[d.name.text if d.name.text != "" else path[strings.last_index_any(path, "/:") + 1:]] = path
			case ^ast.Value_Decl:
				for value in d.values {
					if lit, is_proc := value.derived.(^ast.Proc_Lit); is_proc {
						read_procedure(r, file, source_of(file, d.names[0]), lit)
					}
				}
			}
		}
	}
}

// read_procedure finds the queries that one procedure asks. The operation is the one whose caps it takes,
// so a helper that takes them counts as well. A procedure inside another goes by the name of the outer one.
read_procedure :: proc(r: ^Reader, file: ^ast.File, name: string, lit: ^ast.Proc_Lit) {
	if lit.body == nil {
		return
	}
	p := Procedure {
		file = file,
	}
	visitor := ast.Visitor {
		data  = &p,
		visit = visit,
	}
	ast.walk(&visitor, lit.body)
	for inner in p.inner {
		read_procedure(r, file, name, inner)
	}
	if len(p.calls) == 0 {
		return
	}

	caps := ""
	for field in lit.type.params.list {
		for name in field.names {
			if name.derived.(^ast.Ident).name != "caps" {
				continue
			}
			if pointer, is_pointer := field.type.derived.(^ast.Pointer_Type); is_pointer {
				caps = source_of(file, pointer.elem)
			}
		}
	}
	for call in p.calls {
		word := call.expr.derived.(^ast.Selector_Expr).field.name
		own := 2 if word == "execute" else 3 if word == "query" else 4 // the words own the caps, the text, the row and the failure
		// The lint refuses any other way of giving the text, so a call without a file of queries/ is no query here.
		load := call.args[1].derived.(^ast.Call_Expr) or_continue
		directive := load.expr.derived.(^ast.Basic_Directive) or_continue
		if directive.name != "load" || len(load.args) == 0 || len(call.args) < own {
			continue
		}
		path := source_of(file, load.args[0])
		query := strings.trim_suffix(strings.trim_prefix(path, `"queries/`), `.sql"`)
		if len(query) != len(path) - len(`"queries/.sql"`) || query == "" || strings.contains_any(query, `/\"`) {
			continue
		}
		place := fmt.aprintf("%s:%d", file.fullpath, call.pos.line)
		route, is_operation := r.routes[caps]
		if !is_operation {
			append(&r.problems, fmt.aprintf("%s: this procedure has to take the caps of an operation, as in `caps: ^Orders_Pay_Caps`, so that it is known which one asks this query", place))
			continue
		}
		values: [dynamic]string
		for arg, i in call.args[own:] {
			shown: [dynamic]string
			parts: [dynamic]string
			follow(r, &p, arg, &shown, &parts)
			text := fmt.aprintf("%s%d is %s", r.mark, i + 1, one_line(source_of(file, arg)))
			if len(parts) > 0 {
				text = fmt.aprintf("%s (%s)", text, strings.join(parts[:], "; "))
			}
			append(&values, text)
		}
		append(&r.asked, Asked{fmt.aprintf("%s.sql", query), route, name, file.fullpath, call.pos.line, values[:]})
	}
}

// visit notes where the procedure gives its names their values, where it changes them, and which queries it asks.
visit :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil {
		return nil
	}
	p := (^Procedure)(v.data)
	#partial switch n in node.derived {
	case ^ast.Proc_Lit:
		append(&p.inner, n)
		return nil
	case ^ast.Value_Decl:
		for name, i in n.names {
			value := n.values[i] if len(n.values) == len(n.names) else n.values[0] if len(n.values) == 1 else nil
			make_name(p, name, Made{one_line(source_of(p.file, n)), value, n.pos.line})
		}
	case ^ast.Range_Stmt:
		text := one_line(p.file.src[n.pos.offset:n.expr.end.offset])
		for name in n.vals {
			if name != nil {
				make_name(p, root_of(name), Made{text, n.expr, n.pos.line})
			}
		}
	case ^ast.Assign_Stmt:
		if n.op.kind == .In { 	// switch x in y
			for name in n.lhs {
				make_name(p, name, Made{one_line(source_of(p.file, n)), n.rhs[0], n.pos.line})
			}
		} else {
			for name in n.lhs {
				change(p, name, n.pos.line)
			}
		}
	case ^ast.Unary_Expr:
		if n.op.kind == .And { 	// somebody else may change it
			change(p, n.expr, n.pos.line)
		}
	case ^ast.Call_Expr:
		selector := n.expr.derived.(^ast.Selector_Expr) or_break
		pkg := selector.expr.derived.(^ast.Ident) or_break
		if pkg.name == "runik" && len(n.args) >= 2 && slice.contains([]string{"query", "query_one", "execute"}, selector.field.name) {
			append(&p.calls, n)
		}
	}
	return v
}

make_name :: proc(p: ^Procedure, name: ^ast.Expr, made: Made) {
	if ident, is_ident := name.derived.(^ast.Ident); is_ident && ident.name != "_" {
		if ident.name not_in p.made {
			p.made[ident.name] = {}
		}
		append(&p.made[ident.name], made)
	}
}

change :: proc(p: ^Procedure, expr: ^ast.Expr, line: int) {
	ident, is_ident := root_of(expr).derived.(^ast.Ident)
	if !is_ident || ident.name == "caps" {
		return
	}
	if ident.name not_in p.changed {
		p.changed[ident.name] = {}
	}
	if !slice.contains(p.changed[ident.name][:], line) {
		append(&p.changed[ident.name], line)
	}
}

// root_of gives the name that an expression starts with: order in order.lines, ids in ids[0], x in &x.
root_of :: proc(expr: ^ast.Expr) -> ^ast.Expr {
	#partial switch e in expr.derived {
	case ^ast.Selector_Expr:
		return root_of(e.expr)
	case ^ast.Index_Expr:
		return root_of(e.expr)
	case ^ast.Slice_Expr:
		return root_of(e.expr)
	case ^ast.Paren_Expr:
		return root_of(e.expr)
	case ^ast.Unary_Expr:
		return root_of(e.expr)
	}
	return expr
}

// follow says where each name in a value was made, when the procedure or the app made it: a name of its
// own says little more than that it is a name. Those are followed further, each once.
follow :: proc(r: ^Reader, p: ^Procedure, expr: ^ast.Expr, shown, parts: ^[dynamic]string) {
	Following :: struct {
		r:      ^Reader,
		p:      ^Procedure,
		shown:  ^[dynamic]string,
		parts:  ^[dynamic]string,
	}
	visitor := ast.Visitor {
		data = &Following{r, p, shown, parts},
		visit = proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
			if node == nil {
				return nil
			}
			f := (^Following)(v.data)
			#partial switch n in node.derived {
			case ^ast.Selector_Expr:
				// In order.lines only order is a name of the handler.
				follow(f.r, f.p, n.expr, f.shown, f.parts)
				return nil
			case ^ast.Field_Value:
				follow(f.r, f.p, n.value, f.shown, f.parts)
				return nil
			case ^ast.Implicit_Selector_Expr, ^ast.Proc_Lit:
				return nil
			case ^ast.Ident:
				if slice.contains(f.shown[:], n.name) {
					return nil
				}
				if made, is_made := f.p.made[n.name]; is_made {
					append(f.shown, n.name)
					if len(made) > 1 {
						append(f.parts, fmt.aprintf("%s is made in %d places", n.name, len(made)))
						return nil
					}
					text := made[0].text
					if changed := f.p.changed[n.name]; len(changed) > 0 {
						text = fmt.aprintf("%s, and changed %s", text, "later" if len(changed) == 1 else fmt.tprintf("in %d places", len(changed)))
					}
					append(f.parts, text)
					if made[0].value != nil {
						follow(f.r, f.p, made[0].value, f.shown, f.parts)
					}
				} else if constant, is_constant := f.r.constants[n.name]; is_constant {
					append(f.shown, n.name)
					append(f.parts, constant.text)
					follow(f.r, f.p, constant.value, f.shown, f.parts)
				}
			}
			return v
		},
	}
	ast.walk(&visitor, expr)
}

// write puts together what the handlers ask and what the program says about it, in the form of queries.txt:
//
//	take_from_stock.sql    POST /orders/:id/pay, in orders_pay
//	    $1 is order.lines
//	    reads stock (item, left), changes stock (left)
//	    goes through all of stock
write :: proc(r: ^Reader, described_path, out: string) {
	text, err := os.read_entire_file(described_path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", described_path, err)
		os.exit(1)
	}
	described: []Described
	if json_err := json.unmarshal(text, &described); json_err != nil {
		fmt.eprintfln("%s is not what the command `queries` of the program prints: %v", described_path, json_err)
		os.exit(1)
	}
	b := strings.builder_make()
	refused: [dynamic]string // pairs, each said once
	for a, i in r.asked {
		d: Described
		for each in described {
			if each.route == a.route && each.query == a.query {
				d = each
			}
		}
		if i > 0 {
			strings.write_string(&b, "\n")
		}
		fmt.sbprintfln(&b, "%s    %s, in %s", a.query, a.route, a.asker)
		if len(a.values) > 0 {
			fmt.sbprintfln(&b, "    %s", strings.join(a.values, ", "))
		}
		if d.refused != "" {
			line, reason := where_refused(a.query, d.refused)
			fmt.sbprintfln(&b, "    refused at line %d: %s", line, reason)
			pair := fmt.aprintf("%s\t%s", a.route, a.query)
			if !slice.contains(refused[:], pair) {
				append(&refused, pair)
				append(&r.problems, fmt.aprintf("%s/queries/%s:%d: %s (%s:%d) is refused: %s", r.app, a.query, line, a.route, a.file[len(r.app) + 1:], a.line, reason))
			}
		}
		if touches := touches_of(r, d); touches != "" {
			fmt.sbprintfln(&b, "    %s", touches)
		}
		for remark in d.remarks {
			fmt.sbprintfln(&b, "    %s", remark)
		}
	}
	if os.write_entire_file(out, strings.to_string(b)) != nil {
		fmt.eprintfln("cannot write %s", out)
		os.exit(1)
	}

	dir := fmt.aprintf("%s/queries", r.app)
	infos, _ := os.read_all_directory_by_path(dir, context.allocator)
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for info in infos {
		is_asked := false
		for a in r.asked {
			is_asked ||= a.query == info.name
		}
		if strings.has_suffix(info.name, ".sql") && !is_asked {
			append(&r.problems, fmt.aprintf("%s/%s:1: no handler asks it: give it to runik.query, query_one or execute as #load(\"queries/%s\", string), or delete it", dir, info.name, info.name))
		}
	}
}

// where_refused reads the line out of what the database says: "queries/search.sql:4: permission denied for table stock".
where_refused :: proc(query, refused: string) -> (line: int, reason: string) {
	prefix := fmt.tprintf("queries/%s:", query)
	if !strings.has_prefix(refused, prefix) {
		return 1, refused
	}
	number, _, rest := strings.partition(refused[len(prefix):], ": ")
	found, is_number := strconv.parse_int(number)
	if !is_number || rest == "" {
		return 1, refused
	}
	return found, rest
}

// touches_of says what a query reads and changes: "reads orders (all columns), customers (id, name)".
touches_of :: proc(r: ^Reader, d: Described) -> string {
	VERBS :: [][2]string{{"reads", "reads"}, {"creates", "adds to"}, {"updates", "changes"}, {"deletes", "deletes from"}}
	said: [dynamic]string
	for verb in VERBS {
		tables: [dynamic]string
		for touch in d.touches {
			if touch.does != verb[0] {
				continue
			}
			all := len(r.columns[touch.table]) > 0
			for column in r.columns[touch.table] {
				all &&= slice.contains(touch.columns, column)
			}
			switch {
			case len(touch.columns) == 0:
				append(&tables, touch.table)
			case all:
				append(&tables, fmt.aprintf("%s (all columns)", touch.table))
			case:
				append(&tables, fmt.aprintf("%s (%s)", touch.table, strings.join(touch.columns, ", ")))
			}
		}
		if len(tables) > 0 {
			append(&said, fmt.aprintf("%s %s", verb[1], strings.join(tables[:], ", ")))
		}
	}
	return strings.join(said[:], ", ")
}

parse :: proc(path: string) -> ^ast.File {
	source, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		os.exit(1)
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

source_of :: proc(file: ^ast.File, node: ^ast.Node) -> string {
	return strings.trim_space(file.src[node.pos.offset:node.end.offset])
}

// one_line puts what is written over several lines on one.
one_line :: proc(text: string) -> string {
	return strings.join(strings.fields(text), " ")
}
