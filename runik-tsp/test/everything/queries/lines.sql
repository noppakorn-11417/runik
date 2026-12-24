-- How many lines order $1 has.
select jsonb_array_length(lines)::bigint as lines from orders where id = $1
