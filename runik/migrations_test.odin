package runik

import "core:fmt"
import "core:os"
import "core:testing"
import "core:strings"

@(test)
migration_files_sort_by_version_and_reject_duplicates :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "runik-migrations-*", context.temp_allocator)
	if !testing.expectf(t, err == nil, "no folder for migrations: %v", err) {
		return
	}
	first := fmt.aprintf("%s/10_second.sql", dir)
	second := fmt.aprintf("%s/2_first.sql", dir)
	duplicate := fmt.aprintf("%s/02_other.sql", dir)
	defer {
		os.remove(first)
		os.remove(second)
		os.remove(duplicate)
		os.remove(dir)
	}
	for migration in ([][2]string{{first, "select 10;"}, {second, "select 2;"}}) {
		if write_err := os.write_entire_file_from_string(migration[0], migration[1]); write_err != nil {
			testing.expectf(t, false, "cannot write test migration: %v", write_err)
			return
		}
	}
	migrations, problem := read_migrations(dir)
	if !testing.expect_value(t, problem, "") {
		return
	}
	testing.expect_value(t, len(migrations), 2)
	testing.expect_value(t, migrations[0].version, i64(2))
	testing.expect_value(t, migrations[1].version, i64(10))
	testing.expect_value(t, migrations[0].checksum, "b1bd6d0bfa373a448021e0b2e8311b967e0e7ff45431b7105668662498cc2067")

	if write_err := os.write_entire_file_from_string(duplicate, "select 2;"); write_err != nil {
		testing.expectf(t, false, "cannot write duplicate test migration: %v", write_err)
		return
	}
	_, problem = read_migrations(dir)
	testing.expect(t, strings.contains(problem, "same migration version"), "duplicate migration versions were accepted")
}
