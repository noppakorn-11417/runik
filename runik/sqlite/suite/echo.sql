-- Every value as it came. The two parts of top come in columns of their own.
select ?1 as name, ?2 as kind, ?3 as size, ?4 as weight, ?5 as ready, ?6 as made, ?7 as note, ?8 as parts,
  ?9 ->> 'name' as top_name, ?9 ->> 'count' as top_count, ?10 as ids, ?11 as words
