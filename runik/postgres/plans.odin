// Which tables a query goes through from end to end, for the reviewer.
//
// Postgres knows that from its plan, and a plan depends on how many rows there are: with empty tables it reads
// every table whole, because that is the cheapest way to read nothing. So every table of a store to try things
// in gets MADE_UP rows first. Then Postgres plans the query without values and without the choice to read a
// table whole where an index would do. A table that the plan still reads without narrowing it is one that the
// query goes through, however many rows it has.
//
// This is for the command `queries` of ./check alone. An app that opens to serve never comes here.
package postgres

import runik ".."
import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

MADE_UP :: 20000

// MAKE_UP fills every table that is named with rows that mean nothing: each value is the number of its row, in
// the type of its column, so that every value is there once. Postgres counts the ids itself. What a store to
// try things in notes of each write is switched off meanwhile.
@(private = "file")
MAKE_UP :: `
do $made_up$ declare r record; begin
  for r in select c.oid::regclass::text as name, string_agg(quote_ident(a.attname), ', ' order by a.attnum) as columns, string_agg(v.value, ', ' order by a.attnum) as made,
        string_agg(a.attname || ' ' || format_type(a.atttypid, null), ', ') filter (where v.value is null) as unknown
      from unnest(array[<tables>]::text[]::regclass[]) c(oid) join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped and a.attidentity = '' and a.attgenerated = ''
        join pg_type y on y.oid = a.atttypid cross join lateral (select case
          when y.typcategory = 'N' then 'n'
          when y.typcategory = 'B' then 'n % 2 = 0'
          when y.typcategory = 'S' then $v$'made up ' || n$v$
          when y.typcategory = 'D' then $v$timestamptz '2000-01-01 00:00:00+00' + n * interval '1 hour'$v$
          when y.typname in ('jsonb', 'json') then $v$'[]'$v$
          when y.typname = 'bytea' then $v$decode(md5(n::text), 'hex')$v$
          when y.typname = 'uuid' then 'md5(n::text)::uuid'
          when y.typcategory = 'A' then $v$'{}'$v$
          when not a.attnotnull then 'null' end as value) v
      group by c.oid loop
    if r.unknown is not null then
      raise exception 'no value can be made up for % of %', r.unknown, r.name;
    end if;
    execute format('alter table %s disable trigger user', r.name);
    execute format('insert into %s (%s) select %s from generate_series(1, <rows>) n', r.name, r.columns, r.made);
    execute format('alter table %s enable trigger user', r.name);
    execute format('analyze %s', r.name);
  end loop;
end $made_up$;

create or replace function pg_temp.runik_plan() returns setof text
language plpgsql set plan_cache_mode = force_generic_plan set enable_seqscan = off set max_parallel_workers_per_gather = 0 as $planner$
declare plan jsonb; nulls text;
begin
  select array_to_string(array_fill('null'::text, array[cardinality(parameter_types)]), ', ') into strict nulls from pg_prepared_statements where name = 'runik_plan';
  execute 'explain (format json) execute runik_plan' || case when nulls <> '' then '(' || nulls || ')' else '' end into plan;
  deallocate runik_plan;
  -- A scan goes through its table when no condition of an index narrows it. Under a limit it stops early,
  -- unless it has to look for rows that pass a filter, or a step above it wants all rows before it gives one.
  return query with recursive node(n, limited) as (
      select plan -> 0 -> 'Plan', false
    union all select below.n, (node.limited or node.n ->> 'Node Type' = 'Limit')
        and node.n ->> 'Node Type' not in ('Sort', 'Incremental Sort', 'Aggregate', 'Hash', 'WindowAgg', 'Materialize', 'SetOp', 'Unique', 'Gather Merge')
      from node, jsonb_array_elements(node.n -> 'Plans') below(n))
    select distinct n ->> 'Relation Name' from node
    where n ->> 'Node Type' in ('Seq Scan', 'Index Scan', 'Index Only Scan', 'Bitmap Heap Scan', 'Tid Scan', 'Tid Range Scan', 'Sample Scan')
      and not n ?| array['Index Cond', 'Recheck Cond', 'TID Cond'] and not (limited and not n ? 'Filter')
    order by 1;
end $planner$;`

// make_up puts MADE_UP rows into every table, and gives this connection the function that reads a plan.
make_up :: proc(db: ^Database, schema: string, tables: []^runik.Table) -> (problem: string) {
	names := strings.builder_make()
	for table, i in tables {
		fmt.sbprintf(&names, `%s'"%s"."%s"'`, ", " if i > 0 else "", schema, table.name)
	}
	text, _ := strings.replace_all(MAKE_UP, "<tables>", strings.to_string(names))
	text, _ = strings.replace_all(text, "<rows>", fmt.aprint(MADE_UP))
	_, err := sql(db, text)
	return err.message
}

// whole_tables gives a remark for each table that the plan of a query goes through. make_up comes first.
whole_tables :: proc(db: ^Database, text: string, types: []u32) -> (remarks: []string) {
	sync.lock(&db.lock)
	prepared := pq.prepare(db.conn, "runik_plan", strings.clone_to_cstring(text), c.int(len(types)), raw_data(types))
	sync.unlock(&db.lock)
	defer pq.clear(prepared)
	problem := ""
	if pq.resultStatus(prepared) != COMMAND_OK {
		problem = strings.clone_from_cstring(pq.resultErrorField(prepared, 'M'))
	} else if rows, err := sql(db, "select * from pg_temp.runik_plan()"); err.message != "" {
		sql(db, "deallocate runik_plan")
		problem = err.message
	} else {
		remarks = make([]string, len(rows))
		for row, i in rows {
			remarks[i] = fmt.aprintf("goes through all of %s", row[0])
		}
		return
	}
	// A query that Postgres has read can be planned. If not, the reviewer should know that this was not looked at.
	return slice.clone([]string{fmt.aprintf("nobody has looked at its plan: %s", problem)})
}

// describe says what Postgres knows about a query that an operation asks: what read_query finds in it, and
// which tables its plan goes through.
describe :: proc(app: ^runik.App, route: ^runik.Route, query: ^runik.Query) -> (about: runik.Description) {
	store := (^Store)(app.held)
	role := store.roles[route.number].name
	if role == "" {
		about.refused = fmt.aprintf("%s has no table, so it has nothing to ask SQL about", route.pattern)
		return
	}
	sync.guard(&store.reading)
	db := &store.owner
	types := types_of(store, query)
	lost: string
	if about, lost = read_query(db, role, route.pattern, name_of(query), query.text, types); lost != "" {
		about.refused = fmt.aprintf("%s: Postgres could not be asked: %s", name_of(query), lost)
		return
	}
	if about.refused != "" || !store.tries {
		return
	}
	if !store.made_up {
		if problem := make_up(db, store.schema, store.app.tables[:]); problem != "" {
			about.refused = fmt.aprintf("%s: the rows for its plan could not be made up: %s", name_of(query), problem)
			return
		}
		store.made_up = true
	}
	about.remarks = slice.concatenate([][]string{about.remarks, whole_tables(db, query.text, types)})
	return
}
