-- Sends what is paid and older than $1, at most $2.
update orders set state = 'sent' where state = 'paid' and placed < $1 returning id limit $2
