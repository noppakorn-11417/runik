#+build !freestanding
package runik

import "core:fmt"
import "core:crypto/sha2"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

@(private)
migrate_command :: proc(contract: proc(app: ^App), directory: string) -> int {
	migrations, problem := read_migrations(directory)
	if problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	if the_adapter == nil || the_adapter.migrate == nil {
		fmt.eprintln("this program has no database adapter that supports migrations")
		return 1
	}
	app: App
	if problem = read_contract(&app, contract, nil); problem != "" {
		fmt.eprintln(problem)
		return 1
	}
	address := os.get_env("DATABASE_URL", context.allocator)
	if address == "" {
		fmt.eprintln("set DATABASE_URL to the database to migrate")
		return 1
	}
	applied, migration_problem := the_adapter.migrate(&app, address, migrations)
	if migration_problem != "" {
		fmt.eprintln(migration_problem)
		return 1
	}
	fmt.printfln("applied %d of %d migrations", applied, len(migrations))
	return 0
}

@(private)
read_migrations :: proc(directory: string) -> (migrations: []Migration, problem: string) {
	files, err := os.read_all_directory_by_path(directory, context.allocator)
	if err != nil {
		return nil, fmt.aprintf("cannot read migration directory %s: %v", directory, err)
	}
	found: [dynamic]Migration
	for file in files {
		if !strings.has_suffix(file.name, ".sql") {
			continue
		}
		if file.type != .Regular {
			return nil, fmt.aprintf("%s is not a regular SQL migration file", file.fullpath)
		}
		version_text, separator, name := strings.partition(file.name[:len(file.name)-4], "_")
		if separator != "_" || len(version_text) == 0 || len(name) == 0 {
			return nil, fmt.aprintf("%s must be named <version>_<name>.sql", file.name)
		}
		for digit in version_text {
			if digit < '0' || digit > '9' {
				return nil, fmt.aprintf("%s must start with a positive numeric version", file.name)
			}
		}
		for char in name {
			if !((char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z') ||
			     (char >= '0' && char <= '9') || char == '_' || char == '-') {
				return nil, fmt.aprintf("%s has an invalid migration name", file.name)
			}
		}
		version := strconv.parse_int(version_text) or_else -1
		if version <= 0 {
			return nil, fmt.aprintf("%s has an invalid migration version", file.name)
		}
		bytes, read_err := os.read_entire_file(file.fullpath, context.allocator)
		if read_err != nil {
			return nil, fmt.aprintf("cannot read migration %s: %v", file.fullpath, read_err)
		}
		text := string(bytes)
		if strings.trim_space(text) == "" {
			return nil, fmt.aprintf("%s is empty", file.name)
		}
		append(&found, Migration{
			version  = i64(version),
			name     = file.name,
			checksum = migration_checksum(text),
			text     = text,
		})
	}
	if len(found) == 0 {
		return nil, fmt.aprintf("%s has no .sql migration files", directory)
	}
	slice.sort_by(found[:], proc(a, b: Migration) -> bool {return a.version < b.version})
	for i in 1 ..< len(found) {
		if found[i-1].version == found[i].version {
			return nil, fmt.aprintf("%s and %s have the same migration version", found[i-1].name, found[i].name)
		}
	}
	return found[:], ""
}

@(private)
migration_checksum :: proc(text: string) -> string {
	ctx: sha2.Context_256
	digest: [sha2.DIGEST_SIZE_256]byte
	encoded: [sha2.DIGEST_SIZE_256 * 2]byte
	hex := "0123456789abcdef"
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]byte)text)
	sha2.final(&ctx, digest[:])
	for byte, i in digest {
		encoded[i*2] = hex[byte>>4]
		encoded[i*2+1] = hex[byte&0x0f]
	}
	return strings.clone(string(encoded[:]))
}
