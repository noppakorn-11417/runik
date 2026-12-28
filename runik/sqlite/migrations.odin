package sqlite

import runik ".."
import sq "c"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

Applied_Migration :: struct {
	name:     string,
	checksum: string,
}

migrate :: proc(app: ^runik.App, address: string, migrations: []runik.Migration) -> (applied: int, problem: string) {
	if address == "" || strings.contains(address, "://") {
		return 0, "this app keeps its rows in a file of SQLite: set DATABASE_URL to its path, such as notes.db"
	}
	app.patience = 5 * time.Second
	store := Store{app = app, path = address}
	if problem = open_conn(&store.writer, &store, true); problem != "" {
		return 0, problem
	}
	defer close_conn(&store.writer)
	if sq.set_authorizer(store.writer.db, nil, nil) != .OK {
		return 0, fmt.aprintf("cannot allow migration SQL: %s", sq.message(store.writer.db))
	}
	if problem = script(&store.writer, "begin immediate"); problem != "" {
		return 0, fmt.aprintf("cannot lock migrations: %s", problem)
	}
	committed := false
	defer {
		if !committed {
			if rollback_problem := script(&store.writer, "rollback"); rollback_problem != "" {
				fmt.eprintfln("runik: migration rollback failed: %s", rollback_problem)
			}
		}
	}
	if problem = script(&store.writer, `create table if not exists runik_migrations (
		version integer primary key,
		name text not null,
		checksum text not null
	)`); problem != "" {
		return 0, fmt.aprintf("cannot create migration history: %s", problem)
	}
	rows, problem := rows(&store.writer, "select version, name, checksum from runik_migrations order by version")
	if problem != "" {
		return 0, fmt.aprintf("cannot read migration history: %s", problem)
	}
	found := make(map[i64]Applied_Migration)
	for row in rows {
		if len(row) != 3 {
			return 0, "migration history has an unexpected shape"
		}
		version := strconv.parse_int(row[0]) or_else -1
		if version <= 0 {
			return 0, fmt.aprintf("migration history has an invalid version: %q", row[0])
		}
		found[version] = {name = row[1], checksum = row[2]}
	}
	latest := i64(0)
	for migration in migrations {
		if old, exists := found[migration.version]; exists {
			if old.name != migration.name || old.checksum != migration.checksum {
				return 0, fmt.aprintf("applied migration %s changed; restore the original file and add a new migration", migration.name)
			}
			latest = max(latest, migration.version)
		}
	}
	for version in found {
		present := false
		for migration in migrations {
			if migration.version == version {
				present = true
				break
			}
		}
		if !present {
			return 0, fmt.aprintf("applied migration version %d is missing from the migration directory", version)
		}
	}
	for migration in migrations {
		if _, exists := found[migration.version]; exists {
			continue
		}
		if migration.version <= latest {
			return 0, fmt.aprintf("new migration %s must have a version greater than %d", migration.name, latest)
		}
		if problem = script(&store.writer, migration.text); problem != "" {
			return 0, fmt.aprintf("migration %s failed: %s", migration.name, problem)
		}
		if problem = record_migration(&store.writer, migration); problem != "" {
			return 0, fmt.aprintf("cannot record migration %s: %s", migration.name, problem)
		}
		latest = migration.version
		applied += 1
	}
	if problem = script(&store.writer, "commit"); problem != "" {
		return 0, fmt.aprintf("cannot commit migrations: %s", problem)
	}
	committed = true
	return
}

record_migration :: proc(conn: ^Conn, migration: runik.Migration) -> (problem: string) {
	st, _, result := sq.prepare(conn.db, "insert into runik_migrations (version, name, checksum) values (?1, ?2, ?3)")
	if result != .OK {
		return sq.message(conn.db)
	}
	defer sq.finalize(st)
	if sq.bind_int64(st, 1, migration.version) != .OK {
		return sq.message(conn.db)
	}
	if sq.bind_string(st, 2, migration.name) != .OK {
		return sq.message(conn.db)
	}
	if sq.bind_string(st, 3, migration.checksum) != .OK {
		return sq.message(conn.db)
	}
	if sq.step(st) != .DONE {
		return sq.message(conn.db)
	}
	return
}
