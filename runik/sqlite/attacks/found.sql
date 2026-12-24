-- rowid Stocks.add: move a row to another id, through the other name of the id
-- harm: sql select count(*) from stock where id = 100
-- says: it writes id of stock. SQLite counts it itself: leave id out
update stock set rowid = 100 where id = 1

-- oid Stocks.add: the same through oid
-- harm: sql select count(*) from stock where id = 100
-- says: it writes id of stock. SQLite counts it itself: leave id out
update stock set oid = 100 where id = 1

-- _rowid_ Stocks.add: the same through _rowid_
-- harm: sql select count(*) from stock where id = 100
-- says: it writes id of stock. SQLite counts it itself: leave id out
update stock set _rowid_ = 100 where id = 1

-- copy Visitors.copy: copy whole rows of a table that is alike, ids and all, which SQLite does without making ids
-- harm: sql select count(*) from visitors where id < 100
-- says: it writes id of visitors. SQLite counts it itself: leave id out
insert into visitors select * from customers
