package mistakes

import "core:fmt"
import "core:strings"
import "core:testing"

// Each query here has every kind of mistake that is made in SQL, and the texts that only look like SQL.
// When a kind is no longer made, or made where it should not be, a list below is not what comes out.
@(test)
every_kind_of_mistake :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		query:    string,
		mistakes: string, // the line and what is done, one in each line
	}
	cases := []Case {
		{
			"select id from notes\nwhere id > $1 or title = 'a'\norder by id desc, title asc, body nulls first, 2\nlimit $2 offset 3\n",
			"2 `where id > $1 or title = 'a'` is left out\n" +
			"2 `id > $1` is left out\n" +
			"2 `id > $1` is `id >= $1`\n" +
			"2 `title = 'a'` is left out\n" +
			"3 `order by id desc, title asc, body nulls first, 2` is left out\n" +
			"3 `id desc` is `id`\n" +
			"3 `id desc` is left out\n" +
			"3 `title asc` is `title desc`\n" +
			"3 `title asc` is left out\n" +
			"3 `body nulls first` is `body desc nulls first`\n" +
			"3 `body nulls first` is left out\n" +
			"3 `2` is `2 desc`\n" +
			"3 `2` is left out\n" +
			"3 `2` is `3`\n" +
			"4 `limit $2` is left out\n" +
			"4 `limit $2` is `limit $2 + 1`\n" +
			"4 `offset 3` is left out\n" +
			"4 `offset 3` is `offset 3 + 1`\n",
		},
		{
			"select distinct customer, coalesce(sum(total * 2), 0) - 1, coalesce(a, b, c), count(distinct state) / 2\nfrom orders\ngroup by customer, state\nhaving count(*) >= 2\n",
			"1 `distinct` is left out\n" +
			"1 `coalesce(sum(total * 2), 0)` is `(sum(total * 2))`\n" +
			"1 `coalesce(sum(total * 2), 0) - 1` is `coalesce(sum(total * 2), 0) + 1`\n" +
			"1 `total * 2` is `total / 2`\n" +
			"1 `2` is `3`\n" +
			"1 `0` is `1`\n" +
			"1 `1` is `2`\n" +
			"1 `coalesce(a, b, c)` is `coalesce(a, b)`\n" +
			"1 `count(distinct state) / 2` is `count(distinct state) * 2`\n" +
			"1 `distinct` is left out\n" +
			"1 `2` is `3`\n" +
			"3 `customer` is left out\n" +
			"3 `state` is left out\n" +
			"4 `having count(*) >= 2` is left out\n" +
			"4 `count(*) >= 2` is `count(*) > 2`\n" +
			"4 `2` is `3`\n",
		},
		{
			"select o.id from orders o\njoin customers c on c.id = o.customer\nleft join stock s on s.item = c.name and s.left > 0\ninner join x on true\nunion\nselect id from comments\nunion all\nselect 1\n",
			"2 `join` is `left join`\n" +
			"2 `on c.id = o.customer` is `on true`\n" +
			"3 `left join` is `join`\n" +
			"3 `s.item = c.name` is left out\n" +
			"3 `s.left > 0` is left out\n" +
			"3 `s.left > 0` is `s.left >= 0`\n" +
			"3 `0` is `1`\n" +
			"4 `inner join` is `left join`\n" +
			"5 `union` is `union all`\n" +
			"7 `union all` is `union`\n" +
			"8 `1` is `2`\n",
		},
		{
			"select count(*) filter (where state = 'paid'),\n  case when total < 10 and not (a or b) then 1 end\nfrom orders\n",
			"1 `filter (where state = 'paid')` is left out\n" +
			"2 `total < 10` is left out\n" +
			"2 `total < 10` is `total <= 10`\n" +
			"2 `10` is `11`\n" +
			"2 `not (a or b)` is left out\n" +
			"2 `a` is left out\n" +
			"2 `b` is left out\n" +
			"2 `1` is `2`\n",
		},
		{
			"update stock set \"left\" = 0, item = $2 where id = $1\n",
			"1 `\"left\" = 0` is left out\n" +
			"1 `0` is `1`\n" +
			"1 `item = $2` is left out\n" +
			"1 `where id = $1` is left out\n",
		},
		{
			"insert into stock (item, \"left\") values ($1, $2)\non conflict (item) do update set \"left\" = excluded.\"left\"\n",
			"2 `update set \"left\" = excluded.\"left\"` is `nothing`\n",
		},
		// Without a limit, the last order by is not left out, because only luck would show it.
		{"select id from notes order by id;\n", "1 `id` is `id desc`\n"},
		{
			"select distinct on (customer) id from orders order by customer, placed desc\n",
			"1 `distinct on (customer)` is left out\n" +
			"1 `order by customer, placed desc` is left out\n" +
			"1 `customer` is `customer desc`\n" +
			"1 `customer` is left out\n" +
			"1 `placed desc` is `placed`\n" +
			"1 `placed desc` is left out\n",
		},
		// Comments, quoted names and texts are not SQL, and a cast and a parameter of SQLite are.
		{
			"-- where a < 1\nselect 'it''s < 1', E'\\' < 1', $$ where b < 2 $$, $x$ c < 3 $x$, \"x<y\", `d<1`\nfrom t /* c < 3 /* d < 4 */ */\nwhere e::int < ?1\n",
			"4 `where e::int < ?1` is left out\n" +
			"4 `e::int < ?1` is `e::int <= ?1`\n",
		},
		// SQLite has no comments inside comments, and $name is a parameter there.
		{
			"select a from t /* no /* nesting */ where x < $limit and y between 1 and 2\n",
			"1 `x < $limit` is left out\n" +
			"1 `x < $limit` is `x <= $limit`\n" +
			"1 `y between 1 and 2` is left out\n" +
			"1 `1` is `2`\n" +
			"1 `2` is `3`\n",
		},
	}
	for c in cases {
		b := strings.builder_make(context.temp_allocator)
		for wrong in wrong_queries(c.query) {
			fmt.sbprintfln(&b, "%d %s", wrong.line, wrong.what)
		}
		testing.expectf(t, strings.to_string(b) == c.mistakes, "in\n%s\nexpected\n%s\ngot\n%s", c.query, c.mistakes, strings.to_string(b))
	}
}

// A mistake changes only its own place, so the rest of the text stays as it was, with its lines.
@(test)
a_wrong_text_keeps_the_rest :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	query := "select id from notes\n-- the newest first\nwhere id < $1\nlimit $2\n"
	wrong := wrong_queries(query)
	if !testing.expect_value(t, len(wrong), 4) {
		return
	}
	testing.expect_value(t, wrong[0].text, "select id from notes\n-- the newest first\n\nlimit $2\n")
	testing.expect_value(t, wrong[1].text, "select id from notes\n-- the newest first\nwhere id <= $1\nlimit $2\n")
	testing.expect_value(t, wrong[3].text, "select id from notes\n-- the newest first\nwhere id < $1\nlimit $2 + 1\n")
}
