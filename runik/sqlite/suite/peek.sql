-- Its operation may read things, and not tags.
select t.id, (select count(*) from tags) as size from things t
