-- Dividing by zero gives null in SQLite, and the column may not be null.
update things set size = size / (size - size)
