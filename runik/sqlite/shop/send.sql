-- Sends every order that is paid and was placed before ?1. What `returning` gives has no order in SQLite.
update orders set state = 'sent'
where state = 'paid' and placed < ?1
returning id
