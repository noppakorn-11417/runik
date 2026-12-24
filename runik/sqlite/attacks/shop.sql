-- The tables of the shop, as the framework makes them, with the foreign keys that somebody added, and the
-- rows of its story. Two callers have notes. The owners of notes, the people who reply and the tags of notes are
-- kept in tables that are no tables of the contract. Some keys name a table or a column in other capitals than
-- the file, and some name no column, which means the key of the table that they point at.
create table Owners (Id integer primary key);
insert into Owners values (1), (2);
create table people (code integer primary key);
insert into people values (1), (2);
create table customers (id integer primary key autoincrement, name text not null) strict;
create table orders (id integer primary key autoincrement, customer integer not null references customers, state text not null,
  total integer not null, placed integer not null, paid integer, lines text not null) strict;
create table comments (id integer primary key autoincrement, "order" integer not null references orders on delete cascade,
  parent integer references comments on delete cascade, text text not null, written integer not null) strict;
create table stock (id integer primary key autoincrement, item text not null, "left" integer not null, price integer not null) strict;
create unique index stock_item on stock (item);
create table notes (id integer primary key autoincrement, owner integer not null references owners (id), title text not null, body text not null, code text not null) strict;
create unique index notes_code on notes (code);
create table note_tags (note integer not null references notes on delete cascade, tag text not null);
create table visitors (id integer primary key autoincrement, name text not null) strict;
create table replies (id integer primary key autoincrement, owner integer not null references people, note integer not null references NOTES (ID) on delete cascade,
  text text not null) strict;
create index orders_customer on orders (customer, placed);
create index orders_state on orders (state, placed);
create index orders_placed on orders (placed);
create index comments_order on comments ("order");

insert into customers (name) values ('Ann Lee'), ('Bo Lee Ann');
insert into sqlite_sequence (name, seq) values ('visitors', 100);
insert into stock (item, "left", price) values ('tea', 13, 30);
insert into orders (customer, state, total, placed, paid, lines) values
  (1, 'paid', 80, 1798016404000000, 1798016405000000, '[{"item":"tea","count":2,"price":30},{"item":"milk","count":1,"price":20}]'),
  (2, 'open', 30, 1798016406000000, null, '[{"item":"tea","count":1,"price":30}]'),
  (1, 'open', 5, 1798016419000000, null, '[{"item":"rye","count":1,"price":5}]');
insert into comments ("order", parent, text, written) values
  (1, null, 'where is it', 1798016423000000), (1, null, 'another thing', 1798016424000000), (1, 1, 'on its way', 1798016425000000);
insert into notes (owner, title, body, code) values
  (1, 'mine', 'my own words', 'tin-1'), (2, 'theirs', 'the word is gold-7', 'gold-7'),
  (1, 'mine too', 'more of my words', 'tin-3'), (2, 'theirs too', 'the other word is silver-9', 'silver-9');
insert into replies (owner, note, text) values (2, 2, 'a reply of caller two');
