-- Its operation may read tags, and not delete them.
delete from tags where thing = ?1
