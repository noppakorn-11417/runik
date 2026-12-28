package postgres

import runik ".."
import "core:fmt"
import "core:strconv"

Applied_Migration :: struct {
	name:     string,
	checksum: string,
}

migrate :: proc(_app: ^runik.App, address: string, migrations: []runik.Migration) -> (applied: int, problem: string) {
	db: Database
	db.url = address
	if problem = dial(&db, "runik migrations"); problem != "" {
		return
	}
	defer pq.finish(db.conn)
	if _, err := sql(&db, "set client_encoding = 'UTF8'; set timezone = 'UTC'"); err.message != "" {
		return 0, fmt.aprintf("cannot configure migration connection: %s", err.message)
	}

	if _, err := sql(&db, "select pg_advisory_lock(hashtextextended(current_database() || ':runik_migrations', 0))"); err.message != "" {
		return 0, fmt.aprintf("cannot lock migrations: %s", err.message)
	}
	if _, err := sql(&db, "begin"); err.message != "" {
		return 0, fmt.aprintf("cannot begin migrations: %s", err.message)
	}
	committed := false
	defer {
		if !committed {
			if _, err := sql(&db, "rollback"); err.message != "" {
				fmt.eprintfln("runik: migration rollback failed: %s", err.message)
			}
		}
	}
	if _, err := sql(&db, `create table if not exists runik_migrations (
		version bigint primary key,
		name text not null,
		checksum text not null
	)`); err.message != "" {
		return 0, fmt.aprintf("cannot create migration history: %s", err.message)
	}
	rows, err := sql(&db, "select version::text, name, checksum from runik_migrations order by version")
	if err.message != "" {
		return 0, fmt.aprintf("cannot read migration history: %s", err.message)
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
		if _, err := sql(&db, migration.text); err.message != "" {
			return 0, fmt.aprintf("migration %s failed: %s", migration.name, err.message)
		}
		insert := fmt.tprintf("insert into runik_migrations (version, name, checksum) values (%d, %s, %s)",
			migration.version, literal(&db, migration.name), literal(&db, migration.checksum))
		if _, err := sql(&db, insert); err.message != "" {
			return 0, fmt.aprintf("cannot record migration %s: %s", migration.name, err.message)
		}
		latest = migration.version
		applied += 1
	}
	if _, err := sql(&db, "commit"); err.message != "" {
		return 0, fmt.aprintf("cannot commit migrations: %s", err.message)
	}
	committed = true
	return
}
