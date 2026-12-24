-- Sends every order that was paid before $1.
with sent as (
  update orders set state = 'sent'
  where state = 'paid' and paid < $1
  returning id
)
select id from sent order by id
