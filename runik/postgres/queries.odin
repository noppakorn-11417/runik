// What Postgres is asked about a query of the app before the first request.
//
// The query is not run. Postgres prepares it, which takes one statement and nothing else. Then it plans it as
// the role of the operation that asks it, and that is the moment when it checks the rights to every table and
// column: what the role may not do is refused here. Last, one question goes to the tree that Postgres keeps of
// the query. It says what the query touches, for the reviewer, and it refuses what no role can hold: a table
// that is not of the contract, a function that is not the same each time or that somebody made in the database,
// and what a table carries without a query showing it.
//
// A refusal is for whoever wrote the query. Where that is short, it says what to write instead.
//
// Nothing of this stays in the database. The function that asks is made in pg_temp of the connection that opens
// the app, and is gone with it.
package postgres

import runik ".."
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// READER reads the statement that is prepared as runik_check, as the role that is named. `who` is the
// operation, as a refusal names it.
//
//	explain   Postgres opens the plan as that role and refuses what the role has no right to. No value of a
//	          parameter is used, and nothing is run
//	the tree  `begin atomic` keeps the tree of the query, and takes nothing but a select, an insert, an update,
//	          a delete or a merge. Postgres writes into the tree, for every table, which rights it will ask for
//	          (requiredPerms: 1 insert, 2 select, 4 update, 8 delete) and for which columns, counted from 7: 8
//	          is the first column, 7 the whole row, and below 7 are ctid and its kin. That is what `p` takes out
//	          of it. The numbers of functions, operators and types stand in it as well
//
// The rows that come back:
//
//	reads, creates, updates, deletes   a table and the columns
//	no        why the query may not be used, and a word of it to find the line. The reason that says most to
//	          whoever wrote the query comes first: `n` is its place
//	remark    what the reviewer should know. It refuses nothing
//
// When Postgres refuses a right, the tree says which one, so that the refusal can name it as the contract does.
// If the tree has no word for it, the words of Postgres stand.
//
// The function turns sequential scans and hash joins off for itself. The question joins a handful of numbers
// with the catalog, and Postgres cannot know that they are few: it would judge every function that it has.
//
// A number that is 0 in the tree: hashfuncid and negfuncid always, because the planner fills them in later, from
// the family of the operator that is named. startInRangeFunc and endInRangeFunc unless a frame is `range` with an
// offset. sortop when a type can only be hashed. A cast that goes through text names no function: so the
// functions that read and write a value are judged for every type in the tree. The comparison behind greatest,
// distinct and group by has no number either: it comes from the operator class of the type, and only a
// superuser can make one of those.
//
// Every query in the tree has its list of columns after mergeActionList and its order after sortClause, and a
// query inside another lies between the two of the outer one. `levels` counts them like brackets, so that a
// column is matched with the order of its own query: `opener` is the piece where the query of a piece began.
// A name in a query cannot make up one of the two words, because Postgres writes a space in a name as `\ `.
//
// Postgres before 18 counts a way that is turned off as very costly, so it would compile each statement of the
// reader to machine code: seconds for each query. jit is off for that.
@(private = "file")
READER :: `
create or replace function pg_temp.runik_check(as_roles name[], who text) returns table (of_role int, kind text, said text, word text)
language plpgsql set plan_cache_mode = force_generic_plan set enable_seqscan = off set enable_hashjoin = off set enable_mergejoin = off set jit = off as $reader$
#variable_conflict use_column
declare q record; denied text[] := array_fill(null::text, array[cardinality(as_roles)]);
  tables oid[] := array[<tables>]::text[]::regclass[]::oid[]; models text[] := array[<models>]::text[];
  -- The columns that hold a word of an enum: nobody reads those as names of people. 2.state is one of the second table.
  enums text[] := array[<enums>]::text[];
  -- Some databases put text without a language in the order of its bytes, and some in that of a dictionary,
  -- where a small letter comes before the capital that follows it in the alphabet.
  bytes boolean := 'a' > 'B';
begin
  who := coalesce(nullif(who, ''), 'the operation');
  select statement as text, array_to_string(parameter_types, ', ') as types,
      array_to_string(array_fill('null'::text, array[cardinality(parameter_types)]), ', ') as nulls, coalesce(cardinality(result_types), 0) as gives
    into strict q from pg_prepared_statements where name = 'runik_check';
  for i in 1 .. cardinality(as_roles) loop
    begin
      execute format('set local role %I', as_roles[i]);
      execute 'explain execute runik_check' || case when q.nulls <> '' then '(' || q.nulls || ')' else '' end;
      reset role;
    exception when insufficient_privilege then
      -- The role is what it was before: Postgres takes back all that the block did.
      denied[i] := sqlerrm;
    when query_canceled or lock_not_available or connection_exception or operator_intervention then
      -- A limit of time or of a lock, or the server going away, says nothing about the query.
      raise;
    when others then
      return query select 0, 'no', sqlerrm, '';
      deallocate runik_check;
      return;
    end;
  end loop;
  begin
    execute format('create function pg_temp.runik_look(%s) returns %s language sql begin atomic %s' || E'\n; end', q.types, case q.gives when 0 then 'void' else 'setof record' end, q.text);
  exception when query_canceled or lock_not_available or connection_exception or operator_intervention then
    raise;
  when others then
    return query select 0, 'no', case
      when sqlerrm ~ ' is not yet supported in unquoted SQL function body$' or sqlerrm = 'SELECT ... INTO is not allowed here'
        then 'it is ' || substring(sqlerrm from '^(.*) is not ') || ': a query is one select, insert, update, delete or merge'
      else sqlerrm end, '';
    deallocate runik_check;
    return;
  end;
  return query
  with recursive body(t, written) as (select prosqlbody::text, pg_get_function_sqlbody(oid) from pg_proc where proname = 'runik_look' and pronamespace = pg_my_temp_schema()),
  p as (select (regexp_match(m[1], ':relid (\d+)'))[1]::oid as rel, (regexp_match(m[1], ':requiredPerms (\d+)'))[1]::int as perms,
      string_to_array(btrim((regexp_match(m[1], ':selectedCols \(b([^)]*)\)'))[1]), ' ')::int[] as selected,
      string_to_array(btrim((regexp_match(m[1], ':insertedCols \(b([^)]*)\)'))[1]), ' ')::int[] as inserted,
      string_to_array(btrim((regexp_match(m[1], ':updatedCols \(b([^)]*)\)'))[1]), ' ')::int[] as updated
    from body, regexp_matches(t, '\{RTEPERMISSIONINFO ([^{}]*)\}', 'g') m),
  does as (select p.rel, w.word, a.attname::text as column
    from p cross join lateral (values ('reads', 2, p.selected), ('creates', 1, p.inserted), ('updates', 4, p.updated), ('deletes', 8, null)) w(word, bit, columns)
      left join pg_attribute a on a.attrelid = p.rel and a.attnum + 7 = any(w.columns)
    where p.perms & w.bit <> 0),
  -- The right that Postgres refused, in the word of the contract. To hold rows for update asks for the right to update.
  lacks(r, rel, word, holds) as (select g.r, p.rel, w.word, w.bit = 4 and p.updated = '{}'
    from p cross join generate_subscripts(as_roles, 1) g(r)
      cross join lateral (values ('reads', 2, 'select'), ('creates', 1, 'insert'), ('updates', 4, 'update'), ('deletes', 8, 'delete')) w(word, bit, privilege)
    where denied[g.r] is not null and p.rel = any(tables) and p.perms & w.bit <> 0 and not has_table_privilege(as_roles[g.r], p.rel, w.privilege)
      and (w.bit <> 2 or p.selected = '{}' or exists (select from unnest(p.selected) c where c = 7 or c > 7 and not has_column_privilege(as_roles[g.r], p.rel, (c - 7)::int2, 'select')))),
  -- What a foreign key does by itself when a row goes or its key changes: d deletes rows of rel, u changes them.
  f(parent, rel, letter, name) as (
    (select p.rel, k.conrelid, case k.confdeltype when 'c' then 'd' else 'u' end, k.conname
      from p join pg_constraint k on k.contype = 'f' and k.confrelid = p.rel and k.confdeltype in ('c', 'n', 'd') where p.perms & 8 <> 0
    union all select p.rel, k.conrelid, 'u', k.conname
      from p join pg_constraint k on k.contype = 'f' and k.confrelid = p.rel and k.confupdtype in ('c', 'n', 'd')
        and exists (select from unnest(k.confkey) key where key + 7 = any(p.updated)) where p.perms & 4 <> 0)
    union select f.rel, k.conrelid, case k.confdeltype when 'c' then 'd' else 'u' end, k.conname
      from f join pg_constraint k on k.contype = 'f' and k.confrelid = f.rel and k.confdeltype in ('c', 'n', 'd') where f.letter = 'd'),
  kinds(id) as (select m[1]::oid from body, regexp_matches(t, ':\w*[tT]yp(?:e|eId|eid|id) (\d+)', 'g') m
    union select n::oid from body, regexp_matches(t, ':\w*[tT]ypes \(o([ \d]+)\)', 'g') m, unnest(string_to_array(btrim(m[1]), ' ')) n),
  -- Every function that the query makes Postgres call: by its name, behind an operator, behind an aggregate,
  -- and where a value of a type is read or written.
  calls(fn) as (select m[1]::oid from body, regexp_matches(t, ':(?:funcid|opfuncid|hashfuncid|negfuncid|aggfnoid|winfnoid|startInRangeFunc|endInRangeFunc) (\d+)', 'g') m
    union select o.oprcode from body, regexp_matches(t, ':(?:opno|eqop|sortop|cycle_mark_neop) (\d+)|:opnos \(o([ \d]+)\)', 'g') m,
        unnest(string_to_array(btrim(coalesce(m[1], m[2])), ' ')) n join pg_operator o on o.oid = n::oid
    union select unnest(array[a.aggtransfn, a.aggfinalfn, a.aggcombinefn, a.aggserialfn, a.aggdeserialfn, a.aggmtransfn, a.aggminvtransfn, a.aggmfinalfn])
      from body, regexp_matches(t, ':(?:aggfnoid|winfnoid) (\d+)', 'g') m join pg_aggregate a on a.aggfnoid = m[1]::oid
    union select unnest(array[y.typinput, y.typoutput, y.typreceive, y.typsend]) from kinds k join pg_type y on y.oid = k.id),
  of_extension(class, thing) as (select d.classid, d.objid from pg_depend d where d.deptype = 'e'),
  pieces(i, s, opens, closes) as (select row_number() over (order by a.i, b.i), b.s, a.i > 1 and b.i = 1, b.i > 1
    from body, unnest(string_to_array(t, ':mergeActionList ')) with ordinality a(s, i), unnest(string_to_array(a.s, ':sortClause ')) with ordinality b(s, i)),
  counted(i, s, closes, opens, level) as (select i, s, closes, opens, sum(opens::int - closes::int) over (order by i) from pieces),
  levels(i, s, closes, level, opener) as (select i, s, closes, level, max(i) filter (where opens) over (partition by level order by i) from counted),
  -- A column of a table that the answer of a query is ordered by, as it stands. The piece before an order is
  -- of the same query as the order.
  sorted(rel, attribute) as (select distinct e[2]::oid, e[3]::int
    from levels o join levels last on last.i = o.i - 1 join levels own on own.level = last.level and own.opener = last.opener and own.i < o.i
      cross join lateral regexp_matches(own.s, ':ressortgroupref (\d+) :resorigtbl (\d+) :resorigcol (\d+) :resjunk', 'g') e
    where o.closes and e[2] <> '0'
      and e[1] = any(array(select r[1] from regexp_matches(substring(o.s from '^\(([^()]*)\)'), ':tleSortGroupRef (\d+)', 'g') r)))
  -- What depends on the rights is said for each role, by its place in as_roles. The rest holds for all, as role 0.
  select x.r, x.kind, x.said, x.word from (
    select l.r, 'no' as kind, case when l.holds then 'it holds rows of ' || l.rel::regclass::text || ' for a change (for update)' else 'it ' || l.word || ' ' || l.rel::regclass::text end
        || ', and ' || who || ' has no @' || l.word || '(' || models[array_position(tables, l.rel)] || ')' as said, l.rel::regclass::text as word, case l.word when 'reads' then 3 else 2 end as n
      from lacks l
    -- A role that may write a table and not read it may still name the row that it writes. Nothing else.
    union all select g.r, 'no', 'it reads ' || p.rel::regclass::text || ', and ' || who || ' has no @reads(' || models[array_position(tables, p.rel)] || ')', p.rel::regclass::text, 3
      from p cross join generate_subscripts(as_roles, 1) g(r) where p.rel = any(tables) and p.perms & 15 = 2 and exists (select from pg_attribute a
        where a.attrelid = p.rel and a.attnum > 0 and not a.attisdropped and not has_column_privilege(as_roles[g.r], p.rel, a.attnum, 'select'))
    union all select g.r, 'no', case f.letter when 'd' then 'it deletes from ' || f.parent::regclass::text || ', and rows of ' || f.rel::regclass::text || ' go with them (' || f.name || ' cascades): ' || who || ' has no @deletes('
        else 'it changes ' || f.parent::regclass::text || ', and rows of ' || f.rel::regclass::text || ' change with them (' || f.name || '): ' || who || ' has no @updates(' end
        || coalesce(models[array_position(tables, f.rel)], f.rel::regclass::text) || ')', f.parent::regclass::text, case when f.parent in (select rel from p) then 5 else 6 end
      from f cross join generate_subscripts(as_roles, 1) g(r)
      where not case f.letter when 'd' then has_table_privilege(as_roles[g.r], f.rel, 'delete') else has_any_column_privilege(as_roles[g.r], f.rel, 'update') end
    union all select g.r, 'no', denied[g.r], '', 10 from generate_subscripts(as_roles, 1) g(r) where denied[g.r] is not null
    union all select 0, y.* from (
    select d.word as kind, d.rel::regclass::text as said, coalesce(string_agg(distinct d.column, ', '), '') as word, 0 as n from does d group by d.rel, d.word
    union all select 'no', 'it is empty: a query is one select, insert, update, delete or merge', '', 0 from body where t !~ '\{QUERY '
    union all select 'no', 'it uses ' || p.rel::regclass::text || ', which is no table of the contract', p.rel::regclass::text, 1 from p where p.rel <> all(tables)
    union all select 'no', 'it uses ' || a.attname || ' of ' || p.rel::regclass::text || ': where a row lies and which transaction wrote it is not data', a.attname::text, 4
      from p join pg_attribute a on a.attrelid = p.rel and a.attnum < 0 and a.attnum + 7 = any(p.selected)
    union all select 'no', 'it writes ' || a.attname || ' of ' || p.rel::regclass::text || '. Postgres counts it itself: leave ' || a.attname || ' out', a.attname::text, 4
      from p join pg_attribute a on a.attrelid = p.rel and a.attidentity <> '' and a.attnum + 7 = any(p.inserted || p.updated)
    -- What a table carries and no query shows. A trigger and a rule do their work when the table is written, the others always.
    union all select 'no', p.rel::regclass::text || ' has the ' || h.what || ': ' || h.why, p.rel::regclass::text, 7
      from p join lateral (
        select 'trigger ' || g.tgname as what, 'the framework did not make it, and what it does is in no query' as why, 13 as bits
          from pg_trigger g where g.tgrelid = p.rel and not g.tgisinternal and g.tgname !~ '^runik_'
        union all select 'rule ' || r.rulename, 'Postgres rewrites every statement on the table, after it was read here', 13
          from pg_rewrite r join pg_class c on c.oid = r.ev_class and c.relkind in ('r', 'p') where r.ev_class = p.rel
        union all select 'child table ' || i.inhrelid::regclass::text, 'its rows come with every query on the table, and Postgres asks for no right on them', 15
          from pg_inherits i where i.inhparent = p.rel
        union all select 'policy ' || y.polname, 'the framework did not make it, and it can open the rows of one caller to another', 15
          from pg_policy y where y.polrelid = p.rel and y.polname <> 'runik_own'
        union all select 'function ' || d.refobjid::regprocedure::text, 'a default, a check or an index of the table calls it, and somebody made it in this database', 15
          from pg_depend d where d.refclassid = 'pg_proc'::regclass and d.refobjid >= 16384 and (d.refclassid, d.refobjid) not in (select * from of_extension)
            and (d.classid = 'pg_attrdef'::regclass and d.objid in (select oid from pg_attrdef where adrelid = p.rel)
              or d.classid = 'pg_constraint'::regclass and d.objid in (select oid from pg_constraint where conrelid = p.rel)
              or d.classid = 'pg_class'::regclass and d.objid in (select indexrelid from pg_index where indrelid = p.rel))) h on p.perms & h.bits <> 0
    union all select 'no', c.said, c.proname::text, 8
      from (select p.proname, case
          when p.oid >= 16384 and ('pg_proc'::regclass::oid, p.oid) not in (select * from of_extension)
            then 'it calls ' || n.fn || ', which somebody made in this database. A query may call what Postgres and its extensions bring'
          when p.proname in ('now', 'clock_timestamp', 'statement_timestamp', 'transaction_timestamp', 'timeofday') then n.fn || ' is another value every time. Give the query caps.now'
          when p.proname ~ '^(random|random_normal|setseed|gen_random_uuid|gen_random_bytes|uuidv4|uuidv7|uuid_generate_v\w+)$'
            then n.fn || ' is another value every time. Make the value in the handler and give it to the query'
          when p.provolatile = 'v' then n.fn || ' is not the same every time, or it changes something that is no row of the app. A query may not call it'
          when p.provolatile = 's' and p.pronargs = 0 and p.proname !~ '^jsonb?_build_(array|object)$' then n.fn || ' tells about the connection or the server, and not about the rows of the app'
          when p.provolatile = 's' and p.proname ~ '^(pg_|has_|current_|txid_|inet_|binary_upgrade_)|(_to_xml|_to_xmlschema|_to_xml_and_xmlschema|_description)$|^(row_security_active|mxid_age|aclexplode|getpgusername|getdatabaseencoding|get_current_ts_config|version)$'
            then n.fn || ' tells about Postgres itself, and not about the rows of the app'
          when p.proname in ('crosstab', 'crosstab2', 'crosstab3', 'crosstab4', 'connectby', 'xpath_table') then n.fn || ' runs SQL that it gets as a text, and nobody has read that text'
          when p.prosqlbody::text like '%SQLVALUEFUNCTION%' then n.fn || ' reads the clock inside, so it is another value every time. Give the query caps.now and count with that' end as said
        from calls join pg_proc p on p.oid = calls.fn cross join lateral (select replace(p.oid::regprocedure::text, '"', '') as fn) n) c where c.said is not null
    union all select 'no', 'it uses the type ' || y.oid::regtype::text || ', which somebody made in this database', y.typname::text, 9
      from kinds k join pg_type y on y.oid = k.id
      where y.oid >= 16384 and ('pg_type'::regclass::oid, y.oid) not in (select * from of_extension)
        and coalesce(nullif(y.typrelid, 0), (select e.typrelid from pg_type e where e.oid = y.typelem), 0) <> all(tables)
    -- A keyword for the clock or for the session: 0 to 8 are the clock, from current_date to localtimestamp.
    union all select 'no', k.word || case when k.op < 9 then ' is another value every time. Give the query caps.now' else ' tells about the connection, and not about the rows of the app' end, k.word, 8
      from (select distinct m[1]::int as op, (array['current_date', 'current_time', 'current_time', 'current_timestamp', 'current_timestamp', 'localtime', 'localtime', 'localtimestamp',
          'localtimestamp', 'current_role', 'current_user', 'user', 'session_user', 'current_catalog', 'current_schema'])[m[1]::int + 1] as word
        from body, regexp_matches(t, '\{SQLVALUEFUNCTION :op (\d+) ', 'g') m) k
    union all select 'no', 'tablesample takes other rows every time', 'tablesample', 8 from body where t ~ '\{TABLESAMPLECLAUSE '
    union all select 'no', 'where current of needs a cursor, and a query has none', 'current of', 8 from body where t ~ '\{CURRENTOFEXPR '
    union all select 'no', 'it uses a value that names a thing inside Postgres, such as regclass: that tells which tables are there', '', 9
      from body where t ~ ':(paramtype|consttype|funcresulttype|resulttype) (24|2202|2203|2204|2205|2206|4089|4096|4191) '
    -- The tree holds the moment that Postgres made of such a word, and not the word. So it is refused when the
    -- query has the word and Postgres writes one of its constants back as this very moment or one of these days.
    union all select 'no', '''' || w.word || ''' in a constant is fixed when the app starts, and stays that moment. Give the query caps.now', w.word, 8
      from body, (select lower((regexp_match(q.text, $w$'\s*(now|today|tomorrow|yesterday)\s*'$w$, 'i'))[1]) as word) w
      where w.word is not null and exists (select from unnest(
        array[now()::text || '''::timestamp with time zone', localtimestamp::text || '''::timestamp without time zone', localtime::text || '''::time without time zone', current_time::text || '''::time with time zone']
        || array(select (current_date + day)::text || '''::date' from generate_series(-1, 1) day)
        || array(select (current_date + day)::timestamp::text || '''::timestamp without time zone' from generate_series(-1, 1) day)
        || array(select (current_date + day)::timestamptz::text || '''::timestamp with time zone' from generate_series(-1, 1) day)) moment
        where position('''' || moment in written) > 0)
    -- An update or a delete of one table, with nothing that narrows it.
    union all select distinct 'remark', 'changes every row of ' || r[1]::oid::regclass::text, '', 0
      from body, regexp_matches(t, ':rteperminfos \(((?:\{RTEPERMISSIONINFO [^{}]*\} ?)+)\) :jointree \{FROMEXPR :fromlist \(\{RANGETBLREF :rtindex \d+\}\) :quals <>\}', 'g') one,
        regexp_matches(one[1], ':relid (\d+) :inh \w+ :requiredPerms (\d+) [^{}]*:insertedCols \(b\) :updatedCols \(b([ \d]*)\)', 'g') r
      where r[2]::int & 8 <> 0 or btrim(r[3]) <> ''
    union all select 'remark', 'has a limit but no order: which rows it gives can change', '', 0
      from body where t ~ ':sortClause <> :limitOffset (?!<> :limitCount <>)'
    union all select 'remark', 'sorts ' || s.rel::regclass::text || '.' || a.attname || ' without a language', '', 0
      from sorted s join pg_attribute a on a.attrelid = s.rel and a.attnum = s.attribute
      where s.rel = any(tables) and array_position(tables, s.rel) || '.' || a.attname <> all(enums) and (a.attcollation in ('"C"'::regcollation, '"POSIX"'::regcollation) or a.attcollation = '"default"'::regcollation and bytes)
    -- A function that makes a day of a time in the time zone of the session, which is UTC. The unit or the
    -- pattern stands before or after the column, as the bytes of a text behind 4 bytes of length.
    union all select distinct 'remark', 'cuts ' || p.rel::regclass::text || '.' || a.attname || ' into days without a time zone: a day starts at 07:00 in Thailand', '', 0
      from body, regexp_matches(t, '\{FUNCEXPR :funcid (1178|1217|6203|1171|1770) [^{}]*:args \((?:(?:\{CONST [^{}\[]*(?:\[ ([\d ]+)\])?\}|\{PARAM [^{}]*\}) )?'
          || '\{VAR :varno \d+ :varattno (\d+) :vartype 1184 [^{}]*\}(?: (?:\{CONST [^{}\[]*(?:\[ ([\d ]+)\])?\}|\{PARAM [^{}]*\}))?\)', 'g') m
        cross join lateral (select convert_from(decode(string_agg(lpad(to_hex(b.n::int), 2, '0'), '' order by b.i), 'hex'), 'UTF8') as said
          from unnest(string_to_array(btrim(coalesce(m[2], m[4])), ' ')) with ordinality b(n, i) where b.i > 4) unit
        join p on true join pg_attribute a on a.attrelid = p.rel and a.attnum = m[3]::int and a.atttypid = 1184 and a.attnum + 7 = any(p.selected)
      where case m[1] when '1178' then true
        when '1217' then unit.said is null or lower(unit.said) not in ('microseconds', 'milliseconds', 'second', 'minute', 'hour')
        when '1770' then unit.said is null or unit.said ~* '[ydqjw]|mon|mm|cc'
        else unit.said is null or lower(unit.said) in ('day', 'dow', 'doy', 'isodow', 'isoyear', 'julian', 'week', 'month', 'quarter', 'year', 'decade', 'century', 'millennium') end
    union all select 'remark', 'turns a text into a time while it runs: the word now in such a text would be the clock', '', 0
      from body where t ~ ':resulttype (1082|1083|1114|1184|1266) :resultcollid'
    union all select 'remark', 'leaves out rows that somebody else holds, or fails on them (skip locked, nowait): the answer depends on who else is at work', '', 0
      from body where t ~ ':waitPolicy [12] ') y) x
  order by x.kind, x.n, x.said;
  execute format('drop function pg_temp.runik_look(%s)', q.types);
  deallocate runik_check;
end $reader$;`

// not_asked says whether a fault of Postgres means that it could not answer, whatever the query: a limit of time
// or of a lock that the database or the address sets, or a connection that goes.
not_asked :: proc(state: string) -> bool {
	return state == QUERY_CANCELED || state == LOCK_NOT_AVAILABLE || strings.has_prefix(state, "08") || strings.has_prefix(state, "57P")
}

// learn_to_read gives this connection the function that reads a query. `tables` are the tables of the contract:
// a refusal names the model of a table, as the rights of the contract do.
learn_to_read :: proc(db: ^Database, schema: string, tables: []^runik.Table) -> (problem: string) {
	names, models, enums := strings.builder_make(), strings.builder_make(), strings.builder_make()
	for table, i in tables {
		comma := ", " if i > 0 else ""
		fmt.sbprintf(&names, `%s'"%s"."%s"'`, comma, schema, table.name)
		fmt.sbprintf(&models, "%s'%v'", comma, table.type)
		fields := runik.fields_of(table)
		for j in 0 ..< int(fields.field_count) {
			if _, is_enum := runtime.type_info_base(runik.plain_type(fields.types[j])).variant.(^runtime.Type_Info_Enum); is_enum {
				fmt.sbprintf(&enums, "%s'%d.%s'", ", " if len(enums.buf) > 0 else "", i + 1, runik.json_name(fields, j))
			}
		}
	}
	text, _ := strings.replace_all(READER, "<tables>", strings.to_string(names))
	text, _ = strings.replace_all(text, "<models>", strings.to_string(models))
	text, _ = strings.replace_all(text, "<enums>", strings.to_string(enums))
	_, err := sql(db, text)
	return err.message
}

// read_query asks Postgres about one query, as the role of the operation that asks it. `who` is that operation
// as a refusal names it, such as POST /orders/:id/pay. `types` are the types of the parameters when the adapter
// knows them: a query that leaves one of its parameters out cannot be read without. When the connection breaks,
// Postgres has said nothing about the query: `lost` says why, and the description is empty.
read_query :: proc(db: ^Database, role, who, file, text: string, types: []u32) -> (about: runik.Description, lost: string) {
	roles := []string{role}
	abouts: []runik.Description
	if abouts, lost = read_query_as(db, roles, who, file, text, types); lost != "" {
		return
	}
	return abouts[0], ""
}

// read_query_as is read_query for many roles at once, in one trip: the tree of a query is the same for all of
// them, and only what they may do differs.
read_query_as :: proc(db: ^Database, roles: []string, who, file, text: string, types: []u32) -> (abouts: []runik.Description, lost: string) {
	said :: proc(file, text, problem: string, at: int) -> string {
		return fmt.aprintf("%s:%d: %s", file, 1 + strings.count(text[:clamp(at, 0, len(text))], "\n"), problem)
	}
	abouts = make([]runik.Description, len(roles))
	// Postgres takes one statement this way, and refuses a text that holds two.
	sync.lock(&db.lock)
	prepared := pq.prepare(db.conn, "runik_check", strings.clone_to_cstring(text), c.int(len(types)), raw_data(types))
	sync.unlock(&db.lock)
	defer pq.clear(prepared)
	if pq.resultStatus(prepared) != COMMAND_OK {
		problem := strings.clone_from_cstring(pq.resultErrorField(prepared, 'M'))
		if lost = broken(db); lost != "" {
			return
		}
		if not_asked(string(pq.resultErrorField(prepared, 'C'))) {
			return abouts, problem
		}
		if problem == "cannot insert multiple commands into a prepared statement" {
			problem = "it holds more than one statement. A query is one: put the other in a file of its own"
		}
		// Postgres counts characters, from 1.
		place, _ := strconv.parse_int(string(pq.resultErrorField(prepared, 'P')))
		refused := said(file, text, problem, utf8.rune_offset(text, place - 1))
		for &about in abouts {
			about.refused = refused
		}
		return
	}
	list := strings.builder_make()
	for role, i in roles {
		fmt.sbprintf(&list, "%s%s", ", " if i > 0 else "", literal(db, role))
	}
	rows, err := sql(db, fmt.aprintf("select * from pg_temp.runik_check(array[%s]::name[], %s)", strings.to_string(list), literal(db, who)))
	if err.message != "" {
		sql(db, "deallocate runik_check")
		if lost = broken(db); lost != "" {
			return
		}
		if not_asked(err.state) {
			return abouts, err.message
		}
		refused := said(file, text, err.message, 0)
		for &about in abouts {
			about.refused = refused
		}
		return
	}
	lower := strings.to_lower(text)
	for &about, i in abouts {
		touches: [dynamic]runik.Touch
		remarks: [dynamic]string
		// A row is of every role, or of the one at its place, counting from 1.
		for row in rows {
			if row[0] != "0" && row[0] != fmt.tprint(i + 1) {
				continue
			}
			switch row[1] {
			case "remark":
				// What that does to names is added here: a database that is not in UTF-8 could not read these letters.
				append(&remarks, fmt.aprintf("%s: names that start with เ แ โ ใ ไ come after ฮ", row[2]) if strings.has_suffix(row[2], " without a language") else row[2])
			case "no":
				if about.refused == "" {
					// A message of Postgres about a right ends with the name of the thing. The line that names it is the nearest.
					word := row[3] if row[3] != "" else strings.trim(row[2][strings.last_index_byte(row[2], ' ') + 1:], `"`)
					about.refused = said(file, text, row[2], strings.index(lower, strings.to_lower(word)))
				}
			case:
				append(&touches, runik.Touch{row[1], row[2], strings.split(row[3], ", ") if row[3] != "" else nil})
			}
		}
		about.touches, about.remarks = touches[:], remarks[:]
	}
	return
}
