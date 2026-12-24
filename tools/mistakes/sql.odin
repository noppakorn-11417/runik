package mistakes

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// A query is made wrong on the tokens of its text. A tree would need the parser of one database, and the
// queries of Postgres and of SQLite are cut by the same code, without knowing which they are. Around a
// mistake the text stays as it is, comments too, so its lines keep their numbers. Brackets make groups, and
// so do `case` and its `end`.

// WRONG_QUERIES is the folder of the copy with a file for each wrong query, "0017 orders.sql" for mistake 17.
WRONG_QUERIES :: "wrong_queries"

Token_Kind :: enum u8 {
	Word,
	Name, // "quoted", or `quoted` in SQLite
	Text, // 'text', E'text', $$text$$
	Number,
	Parameter, // $1, ?1, or $name in SQLite
	Operator,
	Open,
	Close,
	Comma,
	Semicolon,
	Dot,
	Cast, // ::
	Other,
}

Token :: struct {
	kind:    Token_Kind,
	at, end: int,
	word:    string, // in lower case, only for a word
	group:   int, // the token that opens the group this one is in, -1 at the top
	pair:    int, // of a bracket, and of `case` and its `end`: the other one. -1 otherwise
}

// Wrong_Query is the text of a query with one mistake in it.
Wrong_Query :: struct {
	line: int,
	what: string,
	text: string,
}

// Cut is a mistake: the text from at to end becomes with.
@(private = "file")
Cut :: struct {
	at, end: int,
	with:    string,
	place:   int, // where a reader looks for it
	what:    string,
}

@(private = "file")
Mill :: struct {
	text:   string,
	tokens: []Token,
	levels: [][dynamic]int, // the tokens of each group that are not deeper inside, [0] is the top
	cuts:   [dynamic]Cut,
}

// Words before an operator that make it a sign, as in `select -1`, and before a bracket that make it no call.
@(private = "file")
KEYWORDS :: []string{"select", "distinct", "all", "where", "and", "or", "not", "by", "on", "when", "then", "else", "case", "as", "from", "having", "limit", "offset", "in", "is", "like", "ilike", "between", "set", "values", "returning", "with", "join", "using", "over", "filter", "union", "any", "some", "exists", "array", "interval", "return"}

// add_queries puts the queries of an app into the copy, and each of their mistakes into WRONG_QUERIES.
add_queries :: proc(c: ^Copy, app, dir: string) {
	from := fmt.aprintf("%s/queries", app)
	if !os.exists(from) {
		return
	}
	infos, err := os.read_all_directory_by_path(from, context.allocator)
	if err != nil {
		fail("cannot read %s: %v", from, err)
	}
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for folder in ([]string{"queries", WRONG_QUERIES}) {
		if make_err := os.make_directory(fmt.aprintf("%s/%s", dir, folder)); make_err != nil {
			fail("cannot make %s/%s: %v", dir, folder, make_err)
		}
	}
	for info in infos {
		if !strings.has_suffix(info.name, ".sql") {
			continue
		}
		path := fmt.aprintf("%s/%s", from, info.name)
		text, read_err := os.read_entire_file(path, context.allocator)
		if read_err != nil {
			fail("cannot read %s: %v", path, read_err)
		}
		write(fmt.aprintf("%s/queries/%s", dir, info.name), string(text))
		for wrong in wrong_queries(string(text)) {
			append(&c.mistakes, Mistake{path, wrong.line, info.name, wrong.what})
			write(fmt.aprintf("%s/%s/%04d %s", dir, WRONG_QUERIES, len(c.mistakes), info.name), wrong.text)
		}
	}

	write :: proc(path, text: string) {
		if err := os.write_entire_file(path, text); err != nil {
			fail("cannot write %s: %v", path, err)
		}
	}
}

// wrong_queries makes a query wrong in each place where it can be, one place at a time.
wrong_queries :: proc(text: string) -> []Wrong_Query {
	m := Mill {
		text   = text,
		tokens = tokens_of(text),
	}
	m.levels = make([][dynamic]int, len(m.tokens) + 1)
	for t, i in m.tokens {
		if t.pair < 0 || t.pair > i { 	// one that closes belongs to the one that opens
			append(&m.levels[t.group + 1], i)
		}
	}
	for group in -1 ..< len(m.tokens) {
		clauses(&m, group)
	}
	operators(&m)

	slice.stable_sort_by(m.cuts[:], proc(a, b: Cut) -> bool {return a.place < b.place})
	// The same text twice is one mistake, and a text that did not change is none.
	seen := make(map[string]bool)
	seen[text] = true
	wrong: [dynamic]Wrong_Query
	for cut in m.cuts {
		changed := strings.concatenate({text[:cut.at], cut.with, text[cut.end:]})
		if !seen[changed] {
			seen[changed] = true
			append(&wrong, Wrong_Query{1 + strings.count(text[:cut.place], "\n"), cut.what, changed})
		}
	}
	return wrong[:]
}

tokens_of :: proc(s: string) -> []Token {
	is_word :: proc(c: u8) -> bool {
		return c == '_' || c == '$' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c >= 0x80
	}
	is_digit :: proc(c: u8) -> bool {
		return c >= '0' && c <= '9'
	}
	OPERATOR :: "+-*/<>=~!@#%^&|?"
	tokens: [dynamic]Token
	for i := 0; i < len(s); {
		c := s[i]
		next: u8 = s[i + 1] if i + 1 < len(s) else 0
		start, kind := i, Token_Kind.Other
		switch {
		case c == ' ' || c == '\t' || c == '\n' || c == '\r':
			i += 1
			continue
		case c == '-' && next == '-':
			for i < len(s) && s[i] != '\n' {
				i += 1
			}
			continue
		case c == '/' && next == '*':
			i = comment_end(s, i)
			continue
		case c == '\'':
			// E'...' has escapes with a backslash. X'...' of SQLite, B'...' and N'...' are text as well.
			has_escapes := false
			if n := len(tokens); n > 0 && tokens[n - 1].kind == .Word && tokens[n - 1].end == i && len(tokens[n - 1].word) == 1 && strings.contains("ebxn", tokens[n - 1].word) {
				has_escapes = tokens[n - 1].word == "e"
				start = tokens[n - 1].at
				pop(&tokens)
			}
			for i += 1; i < len(s); {
				if has_escapes && s[i] == '\\' {
					i += 2
				} else if s[i] == '\'' && i + 1 < len(s) && s[i + 1] == '\'' {
					i += 2
				} else if s[i] == '\'' {
					break
				} else {
					i += 1
				}
			}
			i = min(i + 1, len(s))
			kind = .Text
		case c == '"' || c == '`':
			for i += 1; i < len(s); {
				if s[i] == c && i + 1 < len(s) && s[i + 1] == c {
					i += 2
				} else if s[i] == c {
					break
				} else {
					i += 1
				}
			}
			i = min(i + 1, len(s))
			kind = .Name
		case (c == '$' || c == '?') && is_digit(next):
			for i += 1; i < len(s) && is_digit(s[i]); {
				i += 1
			}
			kind = .Parameter
		case c == '$':
			// $tag$text$tag$ in Postgres, and $name a parameter in SQLite.
			j := i + 1
			for j < len(s) && s[j] != '$' && is_word(s[j]) {
				j += 1
			}
			if j < len(s) && s[j] == '$' {
				tag := s[i:j + 1]
				close := strings.index(s[j + 1:], tag)
				i = j + 1 + close + len(tag) if close >= 0 else len(s)
				kind = .Text
			} else {
				i = j
				kind = .Parameter
			}
		case c == '0' && (next == 'x' || next == 'X'):
			for i += 2; i < len(s) && strings.index_byte("0123456789abcdefABCDEF_", s[i]) >= 0; {
				i += 1
			}
			kind = .Number
		case is_digit(c) || (c == '.' && is_digit(next)):
			for i < len(s) {
				d := s[i]
				if is_digit(d) || d == '.' || d == '_' || d == 'e' || d == 'E' || ((d == '+' || d == '-') && (s[i - 1] == 'e' || s[i - 1] == 'E')) {
					i += 1
				} else {
					break
				}
			}
			kind = .Number
		case is_word(c):
			for i < len(s) && is_word(s[i]) {
				i += 1
			}
			kind = .Word
		case c == '(' || c == '[':
			i += 1
			kind = .Open
		case c == ')' || c == ']':
			i += 1
			kind = .Close
		case c == ',':
			i += 1
			kind = .Comma
		case c == ';':
			i += 1
			kind = .Semicolon
		case c == ':' && next == ':':
			i += 2
			kind = .Cast
		case c == '.':
			i += 1
			kind = .Dot
		case strings.index_byte(OPERATOR, c) >= 0:
			for i < len(s) && strings.index_byte(OPERATOR, s[i]) >= 0 {
				if i > start && i + 1 < len(s) && ((s[i] == '-' && s[i + 1] == '-') || (s[i] == '/' && s[i + 1] == '*')) {
					break
				}
				i += 1
			}
			// As in Postgres: a long operator ends in + or - only when it also has one of ~!@#%^&|?, so that
			// `<-1` is `<` and `-1`.
			for i - start > 1 && (s[i - 1] == '+' || s[i - 1] == '-') {
				is_special := false
				for k in start ..< i - 1 {
					is_special ||= strings.index_byte("~!@#%^&|?", s[k]) >= 0
				}
				if is_special {
					break
				}
				i -= 1
			}
			kind = .Operator
		case:
			i += 1
		}
		append(&tokens, Token{kind = kind, at = start, end = i, word = strings.to_lower(s[start:i]) if kind == .Word else "", group = -1, pair = -1})
	}

	open: [dynamic]int
	for &t, i in tokens {
		top := open[len(open) - 1] if len(open) > 0 else -1
		t.group = top
		if top >= 0 && ((t.kind == .Close && tokens[top].kind == .Open) || (t.word == "end" && tokens[top].kind == .Word)) {
			pop(&open)
			t.group = open[len(open) - 1] if len(open) > 0 else -1
			t.pair = top
			tokens[top].pair = i
		} else if t.kind == .Open || (t.word == "case" && (i == 0 || tokens[i - 1].kind != .Dot)) {
			append(&open, i)
		}
	}
	return tokens[:]
}

// comment_end finds where a comment ends that starts at i. Postgres lets a comment have comments inside,
// and SQLite does not. When the inner ones never close, the text is for SQLite, and it ends at the first */.
@(private = "file")
comment_end :: proc(s: string, i: int) -> int {
	depth := 0
	for j := i; j + 1 < len(s); {
		switch s[j:j + 2] {
		case "/*":
			depth += 1
			j += 2
		case "*/":
			depth -= 1
			j += 2
			if depth == 0 {
				return j
			}
		case:
			j += 1
		}
	}
	if first := strings.index(s[i + 2:], "*/"); first >= 0 {
		return i + 2 + first + 2
	}
	return len(s)
}

// word gives a token in lower case when it is a word, and not a column after a dot such as `o.limit`.
@(private = "file")
word :: proc(m: ^Mill, p: int) -> string {
	if p < 0 || p >= len(m.tokens) || m.tokens[p].kind != .Word || (p > 0 && m.tokens[p - 1].kind == .Dot) {
		return ""
	}
	return m.tokens[p].word
}

// reach gives the end of a token, and of everything in it when it opens a group.
@(private = "file")
reach :: proc(m: ^Mill, p: int) -> int {
	t := m.tokens[p]
	return m.tokens[t.pair].end if t.pair > p else t.end
}

// shown is a piece of a query in one line, without its comments.
@(private = "file")
shown :: proc(text: string) -> string {
	b := strings.builder_make()
	last := -1
	for t in tokens_of(text) {
		if last >= 0 && t.at > last {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, text[t.at:t.end])
		last = t.end
	}
	return strings.to_string(b)
}

// leave_out takes down that the text from at to end is left out, and shows what is between from and to.
@(private = "file")
leave_out :: proc(m: ^Mill, at, end, from, to: int) {
	append(&m.cuts, Cut{at, end, "", from, fmt.aprintf("`%s` is left out", shown(m.text[from:to]))})
}

// instead takes down that the text from at to end becomes with, and shows what is between from and to.
@(private = "file")
instead :: proc(m: ^Mill, at, end: int, with: string, from, to: int) {
	right := shown(m.text[from:to])
	wrong := shown(strings.concatenate({m.text[from:at], with, m.text[end:to]}))
	append(&m.cuts, Cut{at, end, with, from, fmt.aprintf("`%s` is `%s`", right, wrong)})
}

// clause_end finds where a clause ends: at a word that starts another one, at `;`, at the end of its group,
// and for `on` at a comma.
@(private = "file")
clause_end :: proc(m: ^Mill, list: []int, from: int, at_comma: bool) -> int {
	ENDS :: []string{"where", "group", "having", "window", "order", "limit", "offset", "fetch", "union", "intersect", "except", "returning", "for", "do", "join", "inner", "left", "right", "full", "cross", "natural", "on", "rows", "range", "groups", "from", "set", "values", "select"}
	for i in from ..< len(list) {
		p := list[i]
		if m.tokens[p].kind == .Semicolon || (at_comma && m.tokens[p].kind == .Comma) {
			return i
		}
		w := word(m, p)
		if (w == "left" || w == "right") && p + 1 < len(m.tokens) && m.tokens[p + 1].kind == .Open {
			continue // the functions
		}
		if w == "from" && word(m, list[i - 1]) == "distinct" {
			continue // is distinct from
		}
		if w != "" && slice.contains(ENDS, w) {
			return i
		}
	}
	return len(list)
}

// split cuts a list of tokens at the commas of its level.
@(private = "file")
split :: proc(m: ^Mill, list: []int) -> [][]int {
	parts: [dynamic][]int
	start := 0
	for p, i in list {
		if m.tokens[p].kind == .Comma {
			append(&parts, list[start:i])
			start = i + 1
		}
	}
	if start < len(list) {
		append(&parts, list[start:])
	}
	return parts[:]
}

// leave_each leaves out one part of a list at a time, with the comma or the word that joins it.
@(private = "file")
leave_each :: proc(m: ^Mill, parts: [][]int) {
	if len(parts) < 2 {
		return
	}
	for part, i in parts {
		from, to := m.tokens[part[0]].at, reach(m, part[len(part) - 1])
		if i + 1 < len(parts) {
			leave_out(m, from, m.tokens[parts[i + 1][0]].at, from, to)
		} else {
			before := parts[i - 1]
			leave_out(m, reach(m, before[len(before) - 1]), to, from, to)
		}
	}
}

// condition leaves out one side of `and` and `or`, down to the comparisons. It says whether the condition
// is an `and` at its top, where leaving out all of it says nothing more.
@(private = "file")
condition :: proc(m: ^Mill, list: []int) -> (is_and: bool) {
	if len(list) == 0 {
		return
	}
	cut :: proc(m: ^Mill, list: []int, by: string) -> [][]int {
		parts: [dynamic][]int
		start, is_between := 0, false
		for p, i in list {
			w := word(m, p)
			is_between ||= w == "between"
			if w == by && by == "and" && is_between {
				is_between = false // the `and` of `between`
			} else if w == by {
				append(&parts, list[start:i])
				start = i + 1
			}
		}
		append(&parts, list[start:])
		return parts[:]
	}
	if ors := cut(m, list, "or"); len(ors) > 1 {
		leave_each(m, ors)
		for part in ors {
			condition(m, part)
		}
		return
	}
	if ands := cut(m, list, "and"); len(ands) > 1 {
		leave_each(m, ands)
		for part in ands {
			condition(m, part)
		}
		return true
	}
	// (a or b), and not (a or b)
	inner := list
	if len(inner) == 2 && word(m, inner[0]) == "not" {
		inner = inner[1:]
	}
	if len(inner) == 1 && m.tokens[inner[0]].kind == .Open && m.tokens[inner[0]].pair > inner[0] {
		condition(m, m.levels[inner[0] + 1][:])
	}
	return
}

// clauses makes the mistakes in the clauses of a group: what is left out of a `where`, an `order by`, a
// `join` that becomes another one.
@(private = "file")
clauses :: proc(m: ^Mill, group: int) {
	list := m.levels[group + 1][:]
	tokens := m.tokens
	for p, li in list {
		t := tokens[p]
		before := word(m, list[li - 1]) if li > 0 else ""
		after := word(m, list[li + 1]) if li + 1 < len(list) else ""
		switch w := word(m, p); w {
		case "when":
			// The condition of a `case`, up to its `then`.
			if group < 0 || word(m, group) != "case" {
				continue
			}
			e := li + 1
			for e < len(list) && word(m, list[e]) != "then" {
				e += 1
			}
			condition(m, list[li + 1:e])
		case "where", "having":
			e := clause_end(m, list, li + 1, false)
			if e == li + 1 {
				continue
			}
			end := reach(m, list[e - 1])
			if !condition(m, list[li + 1:e]) {
				at, to := t.at, end
				if group >= 0 && li == 0 && word(m, group - 1) == "filter" {
					at, to = tokens[group - 1].at, tokens[tokens[group].pair].end
				}
				leave_out(m, at, to, at, to)
			}
		case "on":
			if after == "conflict" || before == "distinct" {
				continue
			}
			e := clause_end(m, list, li + 1, true)
			if e == li + 1 {
				continue
			}
			cond := list[li + 1:e]
			end := reach(m, cond[len(cond) - 1])
			if !condition(m, cond) && !(len(cond) == 1 && word(m, cond[0]) == "true") {
				instead(m, tokens[cond[0]].at, end, "true", t.at, end)
			}
		case "order":
			if after != "by" {
				continue
			}
			e := clause_end(m, list, li + 2, false)
			items := split(m, list[li + 2:e])
			if len(items) == 0 {
				continue
			}
			end := reach(m, list[e - 1])
			// The last `order by` of a query without a limit only decides the order of the same rows. When it is
			// left out, they come as the database finds them, and that is often the right order by luck: a story
			// noticed it in some runs and not in others. With a limit or `distinct on` it decides which rows come.
			if group >= 0 || takes_some(m, list) {
				leave_out(m, t.at, end, t.at, end)
			}
			for item in items {
				from, to := tokens[item[0]].at, reach(m, item[len(item) - 1])
				turned := false
				for q, k in item {
					switch word(m, q) {
					case "desc":
						instead(m, reach(m, item[k - 1]), tokens[q].end, "", from, to)
					case "asc":
						instead(m, tokens[q].at, tokens[q].end, "desc", from, to)
					case "nulls", "using":
						instead(m, reach(m, item[k - 1]), reach(m, item[k - 1]), " desc", from, to)
					case:
						continue
					}
					turned = true
					break
				}
				if !turned {
					instead(m, to, to, " desc", from, to)
				}
			}
			leave_each(m, items)
		case "group":
			if after == "by" {
				leave_each(m, split(m, list[li + 2:clause_end(m, list, li + 2, false)]))
			}
		case "limit", "offset":
			e := clause_end(m, list, li + 1, false)
			if e == li + 1 || word(m, list[li + 1]) == "all" {
				continue
			}
			end := reach(m, list[e - 1])
			leave_out(m, t.at, end, t.at, end)
			instead(m, end, end, " + 1", t.at, end)
		case "distinct":
			if before == "is" || before == "not" {
				continue
			}
			is_call := group >= 1 && li == 0 && tokens[group].kind == .Open && tokens[group - 1].kind == .Word
			if before != "select" && !is_call {
				continue
			}
			end := t.end
			if after == "on" && li + 2 < len(list) && tokens[list[li + 2]].kind == .Open {
				end = reach(m, list[li + 2])
			}
			leave_out(m, t.at, end, t.at, end)
		case "coalesce":
			if p + 1 >= len(tokens) || tokens[p + 1].kind != .Open {
				continue
			}
			values := split(m, m.levels[p + 2][:])
			close := tokens[tokens[p + 1].pair].end
			if len(values) == 2 {
				first := values[0]
				instead(m, t.at, close, fmt.aprintf("(%s)", m.text[tokens[first[0]].at:reach(m, first[len(first) - 1])]), t.at, close)
			} else if len(values) > 2 {
				last, one_before := values[len(values) - 1], values[len(values) - 2]
				instead(m, reach(m, one_before[len(one_before) - 1]), reach(m, last[len(last) - 1]), "", t.at, close)
			}
		case "union":
			if after == "all" {
				instead(m, t.end, tokens[list[li + 1]].end, "", t.at, tokens[list[li + 1]].end)
			} else {
				instead(m, t.end, t.end, " all", t.at, t.end)
			}
		case "set":
			is_update := false
			for k := li - 1; k >= 0 && tokens[list[k]].kind != .Semicolon; k -= 1 {
				is_update ||= word(m, list[k]) == "update"
			}
			if !is_update {
				continue
			}
			e := clause_end(m, list, li + 1, false)
			items := split(m, list[li + 1:e])
			if len(items) > 1 {
				leave_each(m, items)
			} else if len(items) == 1 && before == "update" && li >= 2 && word(m, list[li - 2]) == "do" {
				from, end := tokens[list[li - 1]].at, reach(m, list[e - 1])
				instead(m, from, end, "nothing", from, end)
			}
		case "join":
			switch before {
			case "inner":
				from := tokens[list[li - 1]].at
				instead(m, from, t.end, "left join", from, t.end)
			case "left":
				from := tokens[list[li - 1]].at
				instead(m, from, t.end, "join", from, t.end)
			case "outer":
				if li >= 2 && word(m, list[li - 2]) == "left" {
					from := tokens[list[li - 2]].at
					instead(m, from, t.end, "join", from, t.end)
				}
			case "right", "full", "cross", "natural":
			case:
				instead(m, t.at, t.end, "left join", t.at, t.end)
			}
		}
	}
}

// takes_some tells whether a query keeps only some of its rows, by their order.
@(private = "file")
takes_some :: proc(m: ^Mill, list: []int) -> bool {
	for p, i in list {
		w := word(m, p)
		if w == "limit" || w == "offset" || w == "fetch" || (w == "distinct" && i + 1 < len(list) && word(m, list[i + 1]) == "on") {
			return true
		}
	}
	return false
}

// operators moves a boundary, changes + and -, * and /, and makes a number one higher.
@(private = "file")
operators :: proc(m: ^Mill) {
	tokens := m.tokens
	for t, p in tokens {
		text := m.text[t.at:t.end]
		#partial switch t.kind {
		case .Operator:
			other: string
			switch text {
			case "<":
				other = "<="
			case "<=":
				other = "<"
			case ">":
				other = ">="
			case ">=":
				other = ">"
			case "+", "-", "*", "/":
				// Only between two values, not as a sign or as the * of `count(*)`.
				if p == 0 || p + 1 == len(tokens) || !is_value(m, p - 1) {
					continue
				}
				switch text {
				case "+":
					other = "-"
				case "-":
					other = "+"
				case "*":
					other = "/"
				case "/":
					other = "*"
				}
			}
			if other != "" {
				instead(m, t.at, t.end, other, tokens[operand_before(m, p)].at, reach(m, operand_after(m, p)))
			}
		case .Number:
			value, ok := strconv.parse_i64(text)
			if !ok {
				continue
			}
			if w := word(m, p - 1); w == "limit" || w == "offset" {
				continue // the limit itself is one higher already
			}
			instead(m, t.at, t.end, fmt.aprint(value + 1), t.at, t.end)
		}
	}
}

// is_value tells whether a token can end a value, so that an operator after it is between two.
@(private = "file")
is_value :: proc(m: ^Mill, p: int) -> bool {
	t := m.tokens[p]
	#partial switch t.kind {
	case .Number, .Parameter, .Name, .Text, .Close:
		return true
	case .Word:
		return t.word == "end" || (p >= 1 && m.tokens[p - 1].kind == .Dot) || !slice.contains(KEYWORDS, t.word)
	}
	return false
}

// operand_before gives the first token of the value before an operator: a column with its table, a call,
// a bracket, with the casts after it.
@(private = "file")
operand_before :: proc(m: ^Mill, operator: int) -> int {
	p := operator - 1
	for {
		if m.tokens[p].pair >= 0 && m.tokens[p].pair < p {
			p = m.tokens[p].pair
			if m.tokens[p].kind == .Open && p > 0 && m.tokens[p - 1].kind == .Word && is_value(m, p - 1) {
				p -= 1 // a call
			}
		}
		if p >= 2 && (m.tokens[p - 1].kind == .Dot || m.tokens[p - 1].kind == .Cast) {
			p -= 2
			continue
		}
		return p
	}
}

// operand_after gives the last token of the value after an operator.
@(private = "file")
operand_after :: proc(m: ^Mill, operator: int) -> int {
	last := len(m.tokens) - 1
	p := operator + 1
	if p < last && m.tokens[p].kind == .Operator { 	// a sign
		p += 1
	}
	for {
		if p < last && m.tokens[p].kind == .Word && m.tokens[p + 1].kind == .Open && is_value(m, p) {
			p += 1 // a call
		}
		if m.tokens[p].pair > p {
			p = m.tokens[p].pair
		}
		if p + 2 <= last && (m.tokens[p + 1].kind == .Dot || m.tokens[p + 1].kind == .Cast) {
			p += 2
			continue
		}
		return p
	}
}
