// lint holds handlers to a part of Odin where memory bugs, hidden state and answers that change between
// runs cannot be written. It lists what is allowed. Anything it does not name is an error, so a new
// feature of the language starts out forbidden.
//
//	lint words            print the words a handler may use: vocabulary.txt
//	lint <dir>            check every file of an app, except what is generated
//
// A word is allowed when the framework has it now, also before a human has accepted it in vocabulary.txt.
// Otherwise nobody could accept a new word that a handler uses, because ./accept needs a lint that passes.
// The step accepted of ./check waits for that human.
package lint

import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"

// Procedures of core a handler may call. Each takes memory only from context.allocator, neither takes nor
// returns a pointer, and gives the same result for the same arguments. Those of core:log and core:math/rand
// write to the log of the turn and take from its generator, which the framework sets up for every turn: in
// a story they give the same every time, natively and in the sandbox.
CORE := []string {
	"core:fmt.aprintf",
	"core:fmt.tprintf",
	"core:log.debugf",
	"core:log.errorf",
	"core:log.infof",
	"core:log.warnf",
	"core:math.ceil",
	"core:math.floor",
	"core:math.round",
	"core:math/rand.choice",
	"core:math/rand.float64",
	"core:math/rand.int_max",
	"core:math/rand.shuffle",
	"core:slice.clone",
	"core:slice.concatenate",
	"core:slice.contains",
	"core:slice.filter",
	"core:slice.linear_search",
	"core:slice.mapper",
	"core:slice.max",
	"core:slice.min",
	"core:slice.reduce",
	"core:slice.reverse",
	"core:slice.reverse_sort",
	"core:slice.reverse_sort_by",
	"core:slice.reverse_sort_by_key",
	"core:slice.sort",
	"core:slice.sort_by",
	"core:slice.sort_by_key",
	"core:slice.unique",
	"core:strconv.parse_f64",
	"core:strconv.parse_int",
	"core:strings.concatenate",
	"core:strings.contains",
	"core:strings.count",
	"core:strings.equal_fold",
	"core:strings.fields",
	"core:strings.has_prefix",
	"core:strings.has_suffix",
	"core:strings.index",
	"core:strings.join",
	"core:strings.replace_all",
	"core:strings.split",
	"core:strings.split_lines",
	"core:strings.to_lower",
	"core:strings.to_upper",
	"core:strings.trim_prefix",
	"core:strings.trim_space",
	"core:strings.trim_suffix",
	"core:unicode/utf8.rune_count_in_string",
	"core:unicode/utf8.valid_string",
}

// Names of the language itself. Everything else a handler mentions must be declared by the app.
LANGUAGE := []string {
	"bool", "byte", "rune", "string",
	"int", "i8", "i16", "i32", "i64",
	"uint", "u8", "u16", "u32", "u64",
	"f32", "f64", "Maybe",
	"true", "false", "nil", "_",
	"len", "card", "make", "min", "max", "abs", "clamp",
	"append", "inject_at", "ordered_remove", "unordered_remove", "pop",
}

// Builtins that take a dynamic array by address. The other uses of `&` are `for &x in xs` and what an
// operation may do with a table, as in runik.read(&caps.notes, id).
GROWS := []string{"append", "inject_at", "ordered_remove", "unordered_remove", "pop"}

Lint :: struct {
	words:     []string,
	builtins:  map[string]bool, // every builtin of the language, allowed or not
	declared:  map[string]bool, // every name the app declares, in what is generated too
	imports:   map[string]string, // of the current file, name to path
	addresses: map[^ast.Node]bool, // the `&x` nodes that are allowed
	maps:      map[string]bool, // the variables of the current procedure that are one
	lookups:   map[^ast.Node]bool, // where such a variable or the type of one is allowed
	texts:     map[^ast.Node]bool, // the #load of each query, which has been looked at
	errors:    int,
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: lint words | lint <dir>")
		os.exit(2)
	}
	if os.args[1] == "words" {
		fmt.println("# Every outside name a handler may use. ./check builds this from runik/words.odin")
		fmt.println("# and tools/lint/lint.odin. A change needs ./accept.")
		for word in words() {
			fmt.println(word)
		}
		return
	}

	l := Lint {
		words = words(),
	}
	collect_builtins(&l)
	check_package(&l, os.args[1])
	os.exit(1 if l.errors > 0 else 0)
}

// words are the public names of runik/words.odin and the procedures of core in CORE.
words :: proc() -> []string {
	found: [dynamic]string
	for decl in parse("runik/words.odin").decls {
		value := decl.derived.(^ast.Value_Decl) or_continue
		append(&found, fmt.aprintf("runik.%s", value.names[0].derived.(^ast.Ident).name))
	}
	slice.sort(found[:])
	append(&found, ..CORE)
	return found[:]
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

// An app that reuses the name of a builtin could hide a call to it, so those names are reserved.
// base:builtin documents them in a file that is not valid Odin; base:runtime marks its own.
collect_builtins :: proc(l: ^Lint) {
	collect :: proc(l: ^Lint, path: string, is_marked: bool) {
		source, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintfln("cannot read %s: %v", path, err)
			os.exit(1)
		}
		marked := false
		text := string(source)
		for line in strings.split_lines_iterator(&text) {
			if strings.has_prefix(line, "@") {
				marked ||= strings.contains(line, "builtin")
				continue
			}
			name, separator, _ := strings.partition(line, "::")
			name = strings.trim_space(name)
			if separator != "" && !strings.contains_any(name, " \t/({") && (marked || !is_marked) {
				l.builtins[name] = true
			}
			marked = false
		}
	}

	collect(l, ODIN_ROOT + "base/builtin/builtin.odin", is_marked = false)
	infos, err := os.read_all_directory_by_path(ODIN_ROOT + "base/runtime", context.allocator)
	if err != nil {
		fmt.eprintln("cannot read base:runtime:", err)
		os.exit(1)
	}
	for info in infos {
		collect(l, info.fullpath, is_marked = true)
	}
}

declare :: proc(names: []^ast.Expr, set: ^map[string]bool) {
	for name in names {
		if name == nil {
			continue
		}
		if ident, ok := name.derived.(^ast.Ident); ok {
			set[ident.name] = true
		}
	}
}

check_package :: proc(l: ^Lint, dir: string) {
	infos, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", dir, err)
		os.exit(1)
	}
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	files: [dynamic]^ast.File
	for info in infos {
		if strings.has_suffix(info.name, ".odin") {
			append(&files, parse(fmt.aprintf("%s/%s", dir, info.name)))
		}
	}

	for file in files {
		collector := ast.Visitor {
			data = l,
			visit = proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
				l := (^Lint)(v.data)
				if node == nil {
					return nil
				}
				#partial switch n in node.derived {
				case ^ast.Value_Decl:
					declare(n.names, &l.declared)
				case ^ast.Field:
					declare(n.names, &l.declared)
				case ^ast.Bit_Field_Field:
					declare({n.name}, &l.declared)
				case ^ast.Range_Stmt:
					for val in n.vals {
						declare({address_of(val)}, &l.declared)
					}
					declare({n.label}, &l.declared)
				case ^ast.For_Stmt:
					declare({n.label}, &l.declared)
				case ^ast.Block_Stmt:
					declare({n.label}, &l.declared)
				case ^ast.Switch_Stmt:
					declare({n.label}, &l.declared)
				case ^ast.Type_Switch_Stmt:
					declare({n.label}, &l.declared)
				case ^ast.Assign_Stmt:
					// `switch v in x` declares v
					if n.op.kind == .In {
						declare(n.lhs, &l.declared)
					}
				}
				return v
			},
		}
		ast.walk(&collector, file)
	}

	check_names(l, dir, is_app = true)
	for file in files {
		if slice.contains(GENERATED, file.fullpath[strings.last_index_byte(file.fullpath, '/') + 1:]) {
			continue
		}
		clear(&l.imports)
		for tag in file.tags {
			complain(l, tag.pos, "a handler has no file tags")
		}
		for decl in file.decls {
			check_decl(l, decl)
		}
	}
}

// GENERATED are the files that ./generate writes into the folder of an app. Every tool skips them, so a file that
// only looks like one would be a way around all of them.
GENERATED :: []string{"contract.gen.odin", "router.gen.odin", "database.gen.odin"}

// check_names refuses any other file that ends in .gen.odin, in the folder of the app and in those below it.
check_names :: proc(l: ^Lint, dir: string, is_app: bool) {
	infos, _ := os.read_all_directory_by_path(dir, context.allocator)
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for info in infos {
		path := fmt.aprintf("%s/%s", dir, info.name)
		if info.type == .Directory {
			check_names(l, path, is_app = false)
		} else if strings.has_suffix(info.name, ".gen.odin") && !(is_app && slice.contains(GENERATED, info.name)) {
			l.errors += 1
			fmt.eprintfln("%s: only the generator writes a file that ends in .gen.odin, and it writes three: contract.gen.odin, router.gen.odin and database.gen.odin. Give this one another name", path)
		}
	}
}

check_decl :: proc(l: ^Lint, decl: ^ast.Stmt) {
	clear(&l.maps)
	#partial switch d in decl.derived {
	case ^ast.Import_Decl:
		path := strings.trim(d.relpath.text, `"`)
		name := path[strings.last_index_any(path, "/:") + 1:]
		if strings.has_suffix(path, "/runik") {
			path = "runik"
		}
		known := false
		for word in l.words {
			known ||= strings.has_prefix(word, path) && strings.has_prefix(word[len(path):], ".")
		}
		if !known {
			complain(l, d.pos, "a handler cannot import %s", path)
		}
		l.imports[d.name.text if d.name.text != "" else name] = path
	case ^ast.Value_Decl:
		if d.is_mutable {
			complain(l, d.pos, "a handler has no global variables: state lives in tables")
		}
		check(l, d)
	case:
		check(l, decl)
	}
}

check :: proc(l: ^Lint, node: ^ast.Node) {
	visitor := ast.Visitor {
		data  = l,
		visit = visit,
	}
	ast.walk(&visitor, node)
}

visit :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	l := (^Lint)(v.data)
	if node == nil {
		return nil
	}
	if node.state_flags != {} {
		complain(l, node.pos, "a handler cannot switch checks off")
	}

	#partial switch n in node.derived {
	// Statements and expressions that only move values around.
	case ^ast.Comment_Group, ^ast.Block_Stmt, ^ast.Empty_Stmt, ^ast.If_Stmt, ^ast.For_Stmt, ^ast.Return_Stmt, ^ast.Case_Clause, ^ast.Branch_Stmt, ^ast.Defer_Stmt:
	case ^ast.Basic_Lit, ^ast.Comp_Lit, ^ast.Paren_Expr, ^ast.Slice_Expr, ^ast.Ternary_If_Expr, ^ast.Or_Else_Expr, ^ast.Or_Return_Expr, ^ast.Or_Branch_Expr, ^ast.Type_Assertion:
	// Types that hold plain values.
	case ^ast.Proc_Type, ^ast.Array_Type, ^ast.Dynamic_Array_Type, ^ast.Union_Type, ^ast.Distinct_Type, ^ast.Field_List, ^ast.Bit_Set_Type, ^ast.Bit_Field_Type, ^ast.Bit_Field_Field:

	case ^ast.Value_Decl:
		if len(n.attributes) > 0 {
			complain(l, n.pos, "a handler has no attributes")
			return nil
		}
		if n.is_using {
			complain(l, n.pos, USING)
		}
		if n.is_mutable {
			for name, i in n.names {
				if type := map_type(n.type, n.values[i] if i < len(n.values) else nil); type != nil {
					l.maps[name.derived.(^ast.Ident).name] = true
					l.lookups[name], l.lookups[type] = true, true
				}
			}
		}
		check_use(l, n.names, n.values)
	case ^ast.Assign_Stmt:
		check_use(l, n.lhs, n.rhs)
	case ^ast.Expr_Stmt:
		if checked, ok := n.expr.derived.(^ast.Or_Return_Expr); ok && calls(l, checked, "read") {
			complain(l, n.pos, UNUSED_ROW)
		}
	case ^ast.Field:
		if .Using in n.flags {
			complain(l, n.pos, USING)
		} else if n.flags - {.Ellipsis, .Results, .Tags, .Default_Parameters, .Typeid_Token} != {} {
			complain(l, n.pos, "a field and a parameter have no directives")
		}
	case ^ast.Switch_Stmt:
		if n.partial {
			complain(l, n.pos, PARTIAL)
		}
		is_enum := false
		rest: ^ast.Case_Clause
		for stmt in n.body.derived.(^ast.Block_Stmt).stmts {
			clause := stmt.derived.(^ast.Case_Clause)
			if len(clause.list) == 0 {
				rest = clause
			}
			for choice in clause.list {
				_, is_word := choice.derived.(^ast.Implicit_Selector_Expr)
				is_enum ||= is_word
			}
		}
		if is_enum && rest != nil {
			complain(l, rest.pos, "`case:` hides a value that somebody adds later: name the ones that are left")
		}
	case ^ast.Type_Switch_Stmt:
		if n.partial {
			complain(l, n.pos, PARTIAL)
		}
	case ^ast.Index_Expr:
		l.lookups[n.expr] = true
	case ^ast.Binary_Expr:
		if n.op.kind == .In || n.op.kind == .Not_In {
			l.lookups[n.right] = true
		}
	case ^ast.Basic_Directive:
		switch {
		case n.name == "load" && l.texts[n]:
		case n.name == "load":
			complain(l, n.pos, "#load is only for the text of a query, right where it is asked: runik.query(&caps.sql, #load(\"queries/list.sql\", string), Note, ...)")
		case n.name != "soa" && n.name != "simd":
			complain(l, n.pos, "#%s is outside the safe subset", n.name)
		}
	case ^ast.Enum_Type:
		for field in n.fields {
			if value, ok := field.derived.(^ast.Field_Value); ok {
				check(l, value.value)
			}
		}
		return nil
	case ^ast.Proc_Lit:
		if n.body == nil || n.tags != {} {
			complain(l, n.pos, "a handler cannot switch checks off or call foreign code")
			return nil
		}
	case ^ast.Struct_Type:
		if n.is_raw_union || n.is_packed || n.align != nil {
			complain(l, n.pos, "a handler cannot control the layout of a struct")
		}
	case ^ast.Range_Stmt:
		for val in n.vals {
			if address_of(val) != val {
				l.addresses[val] = true
			}
		}
	case ^ast.Call_Expr:
		if len(n.args) == 0 {
			break
		}
		if callee, ok := n.expr.derived.(^ast.Ident); ok {
			if slice.contains(GROWS, callee.name) {
				l.addresses[n.args[0]] = true
			}
			if callee.name == "len" {
				l.lookups[n.args[0]] = true
			}
		}
		if callee, ok := n.expr.derived.(^ast.Selector_Expr); ok {
			pkg, is_ident := callee.expr.derived.(^ast.Ident)
			_, is_field := address_of(n.args[0]).derived.(^ast.Selector_Expr)
			if is_ident && is_field && l.imports[pkg.name] == "runik" {
				l.addresses[n.args[0]] = true
			}
		}
		if calls(l, n, "query") || calls(l, n, "query_one") || calls(l, n, "execute") {
			check_query(l, n)
		}
	case ^ast.Unary_Expr:
		if n.op.kind == .And && !l.addresses[n] {
			complain(l, n.pos, "a handler has no pointers: & is only for runik.read(&caps.notes, id) and its like, append(&xs, x) and for &x in xs")
		}
	case ^ast.Selector_Expr:
		if strings.has_prefix(n.field.name, "_") {
			complain(l, n.pos, "%s belongs to the framework", n.field.name)
		}
		if pkg, ok := n.expr.derived.(^ast.Ident); ok && pkg.name in l.imports {
			word := fmt.tprintf("%s.%s", l.imports[pkg.name], n.field.name)
			if !slice.contains(l.words, word) {
				complain(l, n.pos, "%s is not in vocabulary.txt", word)
			}
			return nil
		}
		check(l, n.expr)
		return nil
	case ^ast.Field_Value:
		check(l, n.value)
		return nil
	case ^ast.Implicit_Selector_Expr:
		return nil
	case ^ast.Ident:
		switch {
		case slice.contains(LANGUAGE, n.name) || n.name in l.imports:
		case l.builtins[n.name]:
			complain(l, n.pos, "%s is a builtin a handler may not use, or name something after", n.name)
		case !l.declared[n.name]:
			complain(l, n.pos, "%s is not available to a handler", n.name)
		case l.maps[n.name] && !l.lookups[n]:
			complain(l, n.pos, "the map %s is for looking things up, as in `x in %s`, %s[x] and len(%s): its order is another one each time", n.name, n.name, n.name, n.name)
		}

	case ^ast.Map_Type:
		if !l.lookups[n] {
			complain(l, n.pos, "a map stays in one procedure, as in `seen: map[string]bool`: its order is another one each time")
		}
	case ^ast.Pointer_Type:
		if elem, ok := n.elem.derived.(^ast.Ident); !ok || !strings.has_suffix(elem.name, "_Caps") {
			complain(l, node.pos, "a handler has no pointers besides its caps")
		}
		return nil
	case ^ast.Multi_Pointer_Type, ^ast.Deref_Expr:
		complain(l, node.pos, "a handler has no pointers besides its caps")
		return nil
	case ^ast.Implicit:
		complain(l, n.pos, "%s belongs to the framework", n.tok.text)
	case:
		complain(l, node.pos, "%s is outside the safe subset", fmt.tprint(reflect.union_variant_typeid(node.derived))[1:])
		return nil
	}
	return v
}

USING :: "a handler has no using: it hides where a name comes from"
PARTIAL :: "a switch names every value: with #partial the compiler does not say which one is forgotten"
UNUSED_ROW :: "nobody uses this row: runik.exists says whether it is there"

// map_type is the map that a variable is declared to be, as in `x: map[K]V`, `x := map[K]V{}` and
// `x := make(map[K]V)`. There is no other way to have one, so nothing here needs to know about types.
map_type :: proc(type, value: ^ast.Expr) -> ^ast.Map_Type {
	type := type
	if type == nil && value != nil {
		#partial switch v in value.derived {
		case ^ast.Comp_Lit:
			type = v.type
		case ^ast.Call_Expr:
			if callee, ok := v.expr.derived.(^ast.Ident); ok && callee.name == "make" && len(v.args) > 0 {
				type = v.args[0]
			}
		}
	}
	if type == nil {
		return nil
	}
	found, _ := type.derived.(^ast.Map_Type)
	return found
}

// check_use finds `_, found := runik.read(...)`, and an answer of runik.exists that goes nowhere.
check_use :: proc(l: ^Lint, names, values: []^ast.Expr) {
	if len(names) == 0 || len(values) != 1 {
		return
	}
	if name, ok := names[0].derived.(^ast.Ident); ok && name.name == "_" {
		switch {
		case calls(l, values[0], "read"):
			complain(l, values[0].pos, UNUSED_ROW)
		case calls(l, values[0], "exists"):
			complain(l, values[0].pos, "nobody uses what runik.exists says")
		}
	}
}

// check_query holds a query to one form, so that whoever reads the handler finds its text in a file, and
// tools/queries knows which operation asks which file: runik.query(&caps.sql, #load("queries/x.sql", string), ...).
check_query :: proc(l: ^Lint, call: ^ast.Call_Expr) {
	word := call.expr.derived.(^ast.Selector_Expr).field.name
	if !is_name(address_of(call.args[0]), "caps", "sql") || address_of(call.args[0]) == call.args[0] {
		complain(l, call.args[0].pos, "a query goes through the caps of its operation: runik.%s(&caps.sql, ...)", word)
	}
	if len(call.args) < 2 {
		return
	}
	load, is_call := call.args[1].derived.(^ast.Call_Expr)
	directive: ^ast.Basic_Directive
	if is_call {
		directive, _ = load.expr.derived.(^ast.Basic_Directive)
	}
	if directive == nil || directive.name != "load" {
		complain(l, call.args[1].pos, "the text of a query is a file of its own: put it in queries/<name>.sql next to the handlers, and write #load(\"queries/<name>.sql\", string) here")
		return
	}
	l.texts[directive] = true
	path := ""
	if len(load.args) == 2 && is_name(load.args[1], "string") {
		if text, is_text := load.args[0].derived.(^ast.Basic_Lit); is_text {
			path = text.tok.text
		}
	}
	name := strings.trim_suffix(strings.trim_prefix(path, `"queries/`), `.sql"`)
	if len(name) == len(path) - len(`"queries/.sql"`) && name != "" && !strings.contains_any(name, `/\"`) {
		return
	}
	complain(l, call.args[1].pos, "a query is a file in the folder queries of the app, loaded as text: #load(\"queries/<name>.sql\", string)")
}

// is_name tells whether an expression is a name, or a field of one, as in is_name(x, "caps", "sql") for caps.sql.
is_name :: proc(expr: ^ast.Expr, names: ..string) -> bool {
	#partial switch e in expr.derived {
	case ^ast.Ident:
		return len(names) == 1 && e.name == names[0]
	case ^ast.Selector_Expr:
		return len(names) > 1 && e.field.name == names[len(names) - 1] && is_name(e.expr, ..names[:len(names) - 1])
	}
	return false
}

// calls tells whether an expression is a call of this word of the framework.
calls :: proc(l: ^Lint, expr: ^ast.Expr, word: string) -> bool {
	#partial switch e in expr.derived {
	case ^ast.Or_Return_Expr:
		return calls(l, e.expr, word)
	case ^ast.Call_Expr:
		callee := e.expr.derived.(^ast.Selector_Expr) or_return
		pkg := callee.expr.derived.(^ast.Ident) or_return
		return l.imports[pkg.name] == "runik" && callee.field.name == word
	}
	return false
}

// address_of strips the & of `&x`, and returns anything else as it is.
address_of :: proc(expr: ^ast.Expr) -> ^ast.Expr {
	if expr != nil {
		if unary, ok := expr.derived.(^ast.Unary_Expr); ok && unary.op.kind == .And {
			return unary.expr
		}
	}
	return expr
}

complain :: proc(l: ^Lint, pos: tokenizer.Pos, format: string, args: ..any) {
	l.errors += 1
	fmt.eprintf("%s(%d:%d) ", pos.file, pos.line, pos.column)
	fmt.eprintfln(format, ..args)
}
