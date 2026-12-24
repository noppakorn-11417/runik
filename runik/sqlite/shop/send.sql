-- Sends every order that was paid before ?1. What `returning` gives has no order in SQLite.
update orders set state = 'sent'
where state = 'paid' and paid < ?1
returning id
