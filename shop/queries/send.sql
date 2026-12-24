-- Sends every order that is paid and was placed before $1.
with sent as (
  update orders set state = 'sent'
  where state = 'paid' and placed < $1
  returning id
)
select id from sent order by id
