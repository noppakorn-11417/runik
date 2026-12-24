-- Every value as it came, each as the type of Postgres that holds it. The two parts of top come in columns of their own.
select $1::text as name, $2::text as kind, $3::integer as size, $4::double precision as weight, $5::boolean as ready,
  $6::timestamptz as made, $7::text as note, $8::jsonb as parts, $9::jsonb ->> 'name' as top_name, ($9::jsonb -> 'count')::bigint as top_count, $10::bigint[] as ids, $11::text[] as words
