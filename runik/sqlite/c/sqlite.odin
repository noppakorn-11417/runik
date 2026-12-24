// The parts of SQLite that the adapter needs, by hand. ./setup builds the library, with the version and the
// options that it names. A name is that of C without its prefix: sqlite3_prepare_v3 is prepare_v3.
package sqlite3

import "core:c"

when ODIN_OS == .Darwin {
	when .Address in ODIN_SANITIZER_FLAGS {
		foreign import lib "../../../.odin/sqlite/libsqlite3_asan.a"
	} else {
		foreign import lib "../../../.odin/sqlite/libsqlite3.a"
	}
} else {
	when .Address in ODIN_SANITIZER_FLAGS {
		foreign import lib {"../../../.odin/sqlite/libsqlite3_asan.a", "system:m", "system:pthread"}
	} else {
		foreign import lib {"../../../.odin/sqlite/libsqlite3.a", "system:m", "system:pthread"}
	}
}

DB :: struct {}
Stmt :: struct {}
Value :: struct {}
Context :: struct {}

// Destructors for bind_text and bind_blob.
STATIC :: uintptr(0)
TRANSIENT :: ~uintptr(0)

Authorizer :: #type proc "c" (user: rawptr, action: Action, a, b, db_name, trigger_or_view: cstring) -> Auth
Update_Hook :: #type proc "c" (user: rawptr, op: Action, db_name, table: cstring, rowid: i64)
Preupdate_Hook :: #type proc "c" (user: rawptr, db: ^DB, op: Action, db_name, table: cstring, old_rowid, new_rowid: i64)
Progress :: #type proc "c" (user: rawptr) -> c.int
Busy :: #type proc "c" (user: rawptr, count: c.int) -> c.int
Compare :: #type proc "c" (user: rawptr, a_len: c.int, a: rawptr, b_len: c.int, b: rawptr) -> c.int
Destroy :: #type proc "c" (p: rawptr)
Function :: #type proc "c" (ctx: ^Context, argc: c.int, argv: [^]^Value)
Final :: #type proc "c" (ctx: ^Context)
Exec_Row :: #type proc "c" (user: rawptr, n: c.int, values: [^]cstring, names: [^]cstring) -> c.int

@(default_calling_convention = "c", link_prefix = "sqlite3_")
foreign lib {
	libversion :: proc() -> cstring ---
	sourceid :: proc() -> cstring ---
	compileoption_used :: proc(name: cstring) -> c.int ---
	initialize :: proc() -> Result ---
	threadsafe :: proc() -> c.int ---

	open_v2 :: proc(filename: cstring, db: ^^DB, flags: Open_Flags, vfs: cstring) -> Result ---
	close_v2 :: proc(db: ^DB) -> Result ---
	exec :: proc(db: ^DB, sql: cstring, callback: Exec_Row, user: rawptr, errmsg: ^cstring) -> Result ---
	errmsg :: proc(db: ^DB) -> cstring ---
	errstr :: proc(r: Result) -> cstring ---
	errcode :: proc(db: ^DB) -> Result ---
	extended_errcode :: proc(db: ^DB) -> Result ---
	error_offset :: proc(db: ^DB) -> c.int ---
	extended_result_codes :: proc(db: ^DB, onoff: c.int) -> Result ---
	busy_timeout :: proc(db: ^DB, ms: c.int) -> Result ---
	busy_handler :: proc(db: ^DB, cb: Busy, user: rawptr) -> Result ---
	limit :: proc(db: ^DB, id: Limit, new_value: c.int) -> c.int ---
	db_config :: proc(db: ^DB, op: DB_Config, #c_vararg args: ..any) -> Result ---
	interrupt :: proc(db: ^DB) ---
	is_interrupted :: proc(db: ^DB) -> c.int ---
	get_autocommit :: proc(db: ^DB) -> c.int ---
	txn_state :: proc(db: ^DB, schema: cstring) -> c.int ---
	changes64 :: proc(db: ^DB) -> i64 ---
	total_changes64 :: proc(db: ^DB) -> i64 ---
	last_insert_rowid :: proc(db: ^DB) -> i64 ---
	set_last_insert_rowid :: proc(db: ^DB, rowid: i64) ---
	wal_checkpoint_v2 :: proc(db: ^DB, schema: cstring, mode: c.int, log, ckpt: ^c.int) -> Result ---
	db_status :: proc(db: ^DB, op: c.int, cur, hiwtr: ^c.int, reset: c.int) -> Result ---
	table_column_metadata :: proc(db: ^DB, schema, table, column: cstring, decl_type, coll_seq: ^cstring, not_null, primary_key, autoinc: ^c.int) -> Result ---

	prepare_v3 :: proc(db: ^DB, sql: cstring, n: c.int, flags: Prepare_Flags, stmt: ^^Stmt, tail: ^cstring) -> Result ---
	step :: proc(stmt: ^Stmt) -> Result ---
	reset :: proc(stmt: ^Stmt) -> Result ---
	finalize :: proc(stmt: ^Stmt) -> Result ---
	clear_bindings :: proc(stmt: ^Stmt) -> Result ---
	sql :: proc(stmt: ^Stmt) -> cstring ---
	expanded_sql :: proc(stmt: ^Stmt) -> cstring ---
	stmt_readonly :: proc(stmt: ^Stmt) -> c.int ---
	stmt_isexplain :: proc(stmt: ^Stmt) -> c.int ---
	stmt_explain :: proc(stmt: ^Stmt, mode: c.int) -> Result ---
	stmt_busy :: proc(stmt: ^Stmt) -> c.int ---
	stmt_status :: proc(stmt: ^Stmt, op: Stmt_Status, reset: c.int) -> c.int ---
	db_handle :: proc(stmt: ^Stmt) -> ^DB ---

	bind_parameter_count :: proc(stmt: ^Stmt) -> c.int ---
	bind_parameter_name :: proc(stmt: ^Stmt, i: c.int) -> cstring ---
	bind_null :: proc(stmt: ^Stmt, i: c.int) -> Result ---
	bind_int64 :: proc(stmt: ^Stmt, i: c.int, v: i64) -> Result ---
	bind_double :: proc(stmt: ^Stmt, i: c.int, v: f64) -> Result ---
	bind_text :: proc(stmt: ^Stmt, i: c.int, s: [^]u8, n: c.int, destructor: uintptr) -> Result ---
	bind_blob :: proc(stmt: ^Stmt, i: c.int, p: rawptr, n: c.int, destructor: uintptr) -> Result ---
	bind_zeroblob64 :: proc(stmt: ^Stmt, i: c.int, n: u64) -> Result ---

	column_count :: proc(stmt: ^Stmt) -> c.int ---
	data_count :: proc(stmt: ^Stmt) -> c.int ---
	column_name :: proc(stmt: ^Stmt, i: c.int) -> cstring ---
	column_decltype :: proc(stmt: ^Stmt, i: c.int) -> cstring ---
	column_database_name :: proc(stmt: ^Stmt, i: c.int) -> cstring ---
	column_table_name :: proc(stmt: ^Stmt, i: c.int) -> cstring ---
	column_origin_name :: proc(stmt: ^Stmt, i: c.int) -> cstring ---
	column_type :: proc(stmt: ^Stmt, i: c.int) -> Type ---
	column_int64 :: proc(stmt: ^Stmt, i: c.int) -> i64 ---
	column_double :: proc(stmt: ^Stmt, i: c.int) -> f64 ---
	column_text :: proc(stmt: ^Stmt, i: c.int) -> [^]u8 ---
	column_blob :: proc(stmt: ^Stmt, i: c.int) -> rawptr ---
	column_bytes :: proc(stmt: ^Stmt, i: c.int) -> c.int ---
	column_value :: proc(stmt: ^Stmt, i: c.int) -> ^Value ---

	value_type :: proc(v: ^Value) -> Type ---
	value_int64 :: proc(v: ^Value) -> i64 ---
	value_double :: proc(v: ^Value) -> f64 ---
	value_text :: proc(v: ^Value) -> [^]u8 ---
	value_blob :: proc(v: ^Value) -> rawptr ---
	value_bytes :: proc(v: ^Value) -> c.int ---

	set_authorizer :: proc(db: ^DB, cb: Authorizer, user: rawptr) -> Result ---
	update_hook :: proc(db: ^DB, cb: Update_Hook, user: rawptr) -> rawptr ---
	preupdate_hook :: proc(db: ^DB, cb: Preupdate_Hook, user: rawptr) -> rawptr ---
	preupdate_old :: proc(db: ^DB, i: c.int, v: ^^Value) -> Result ---
	preupdate_new :: proc(db: ^DB, i: c.int, v: ^^Value) -> Result ---
	preupdate_count :: proc(db: ^DB) -> c.int ---
	preupdate_depth :: proc(db: ^DB) -> c.int ---
	progress_handler :: proc(db: ^DB, n_ops: c.int, cb: Progress, user: rawptr) ---

	create_collation_v2 :: proc(db: ^DB, name: cstring, text_rep: c.int, user: rawptr, compare: Compare, destroy: Destroy) -> Result ---
	create_function_v2 :: proc(db: ^DB, name: cstring, n_arg: c.int, flags: c.int, user: rawptr, func: Function, step: Function, final: Final, destroy: Destroy) -> Result ---
	user_data :: proc(ctx: ^Context) -> rawptr ---
	context_db_handle :: proc(ctx: ^Context) -> ^DB ---
	result_null :: proc(ctx: ^Context) ---
	result_int64 :: proc(ctx: ^Context, v: i64) ---
	result_double :: proc(ctx: ^Context, v: f64) ---
	result_text :: proc(ctx: ^Context, s: [^]u8, n: c.int, destructor: uintptr) ---
	result_error :: proc(ctx: ^Context, msg: [^]u8, n: c.int) ---

	vfs_find :: proc(name: cstring) -> ^VFS ---
	vfs_register :: proc(vfs: ^VFS, make_default: c.int) -> Result ---
	vfs_unregister :: proc(vfs: ^VFS) -> Result ---

	hard_heap_limit64 :: proc(n: i64) -> i64 ---
	soft_heap_limit64 :: proc(n: i64) -> i64 ---
	memory_used :: proc() -> i64 ---
	memory_highwater :: proc(reset: c.int) -> i64 ---
	malloc64 :: proc(n: u64) -> rawptr ---
	free :: proc(p: rawptr) ---
}

// sqlite3_vfs, version 3. The adapter copies the default one and gives it a clock that notices that it was asked.
VFS :: struct {
	version:              c.int,
	os_file_size:         c.int,
	max_pathname:         c.int,
	next:                 ^VFS,
	name:                 cstring,
	app_data:             rawptr,
	open:                 rawptr,
	delete:               rawptr,
	access:               rawptr,
	full_pathname:        rawptr,
	dl_open:              rawptr,
	dl_error:             rawptr,
	dl_sym:               rawptr,
	dl_close:             rawptr,
	randomness:           proc "c" (vfs: ^VFS, n: c.int, out: [^]u8) -> c.int,
	sleep:                rawptr,
	current_time:         proc "c" (vfs: ^VFS, out: ^f64) -> c.int,
	get_last_error:       rawptr,
	current_time_int64:   proc "c" (vfs: ^VFS, out: ^i64) -> c.int,
	set_system_call:      rawptr,
	get_system_call:      rawptr,
	next_system_call:     rawptr,
}

Result :: enum c.int {
	OK         = 0,
	ERROR      = 1,
	INTERNAL   = 2,
	PERM       = 3,
	ABORT      = 4,
	BUSY       = 5,
	LOCKED     = 6,
	NOMEM      = 7,
	READONLY   = 8,
	INTERRUPT  = 9,
	IOERR      = 10,
	CORRUPT    = 11,
	NOTFOUND   = 12,
	FULL       = 13,
	CANTOPEN   = 14,
	PROTOCOL   = 15,
	EMPTY      = 16,
	SCHEMA     = 17,
	TOOBIG     = 18,
	CONSTRAINT = 19,
	MISMATCH   = 20,
	MISUSE     = 21,
	NOLFS      = 22,
	AUTH       = 23,
	FORMAT     = 24,
	RANGE      = 25,
	NOTADB     = 26,
	NOTICE     = 27,
	WARNING    = 28,
	ROW        = 100,
	DONE       = 101,
	// extended codes that the adapter tells apart
	BUSY_SNAPSHOT         = 5 | 2 << 8,
	CONSTRAINT_CHECK      = 19 | 1 << 8,
	CONSTRAINT_FOREIGNKEY = 19 | 3 << 8,
	CONSTRAINT_NOTNULL    = 19 | 5 << 8,
	CONSTRAINT_PRIMARYKEY = 19 | 6 << 8,
	CONSTRAINT_TRIGGER    = 19 | 7 << 8,
	CONSTRAINT_UNIQUE     = 19 | 8 << 8,
	CONSTRAINT_ROWID      = 19 | 10 << 8,
	CONSTRAINT_DATATYPE   = 19 | 12 << 8,
	ERROR_SNAPSHOT        = 1 | 3 << 8,
}

// The action codes of the authorizer, and the op of the hooks (INSERT, DELETE, UPDATE).
Action :: enum c.int {
	CREATE_INDEX        = 1,
	CREATE_TABLE        = 2,
	CREATE_TEMP_INDEX   = 3,
	CREATE_TEMP_TABLE   = 4,
	CREATE_TEMP_TRIGGER = 5,
	CREATE_TEMP_VIEW    = 6,
	CREATE_TRIGGER      = 7,
	CREATE_VIEW         = 8,
	DELETE              = 9,
	DROP_INDEX          = 10,
	DROP_TABLE          = 11,
	DROP_TEMP_INDEX     = 12,
	DROP_TEMP_TABLE     = 13,
	DROP_TEMP_TRIGGER   = 14,
	DROP_TEMP_VIEW      = 15,
	DROP_TRIGGER        = 16,
	DROP_VIEW           = 17,
	INSERT              = 18,
	PRAGMA              = 19,
	READ                = 20,
	SELECT              = 21,
	TRANSACTION         = 22,
	UPDATE              = 23,
	ATTACH              = 24,
	DETACH              = 25,
	ALTER_TABLE         = 26,
	REINDEX             = 27,
	ANALYZE             = 28,
	CREATE_VTABLE       = 29,
	DROP_VTABLE         = 30,
	FUNCTION            = 31,
	SAVEPOINT           = 32,
	RECURSIVE           = 33,
}

Auth :: enum c.int {
	OK     = 0,
	DENY   = 1,
	IGNORE = 2,
}

Type :: enum c.int {
	INTEGER = 1,
	FLOAT   = 2,
	TEXT    = 3,
	BLOB    = 4,
	NULL    = 5,
}

Open_Flag :: enum c.int {
	READONLY     = 0,
	READWRITE    = 1,
	CREATE       = 2,
	URI          = 6,
	MEMORY       = 7,
	NOMUTEX      = 15,
	FULLMUTEX    = 16,
	SHAREDCACHE  = 17,
	PRIVATECACHE = 18,
	NOFOLLOW     = 24,
	EXRESCODE    = 25,
}
Open_Flags :: distinct bit_set[Open_Flag; c.int]

Prepare_Flag :: enum c.uint {
	PERSISTENT = 0,
	NORMALIZE  = 1,
	NO_VTAB    = 2,
	DONT_LOG   = 4,
}
Prepare_Flags :: distinct bit_set[Prepare_Flag; c.uint]

Limit :: enum c.int {
	LENGTH              = 0,
	SQL_LENGTH          = 1,
	COLUMN              = 2,
	EXPR_DEPTH          = 3,
	COMPOUND_SELECT     = 4,
	VDBE_OP             = 5,
	FUNCTION_ARG        = 6,
	ATTACHED            = 7,
	LIKE_PATTERN_LENGTH = 8,
	VARIABLE_NUMBER     = 9,
	TRIGGER_DEPTH       = 10,
	WORKER_THREADS      = 11,
}

DB_Config :: enum c.int {
	ENABLE_FKEY           = 1002,
	ENABLE_TRIGGER        = 1003,
	ENABLE_LOAD_EXTENSION = 1005,
	NO_CKPT_ON_CLOSE      = 1006,
	ENABLE_QPSG           = 1007,
	TRIGGER_EQP           = 1008,
	RESET_DATABASE        = 1009,
	DEFENSIVE             = 1010,
	WRITABLE_SCHEMA       = 1011,
	LEGACY_ALTER_TABLE    = 1012,
	DQS_DML               = 1013,
	DQS_DDL               = 1014,
	ENABLE_VIEW           = 1015,
	LEGACY_FILE_FORMAT    = 1016,
	TRUSTED_SCHEMA        = 1017,
	STMT_SCANSTATUS       = 1018,
	REVERSE_SCANORDER     = 1019,
	ENABLE_ATTACH_CREATE  = 1020,
	ENABLE_ATTACH_WRITE   = 1021,
	ENABLE_COMMENTS       = 1022,
}

Stmt_Status :: enum c.int {
	FULLSCAN_STEP = 1,
	SORT          = 2,
	AUTOINDEX     = 3,
	VM_STEP       = 4,
	REPREPARE     = 5,
	RUN           = 6,
	FILTER_MISS   = 7,
	FILTER_HIT    = 8,
	MEMUSED       = 99,
}

UTF8 :: 1
DETERMINISTIC :: 0x000000800
DIRECTONLY :: 0x000080000
INNOCUOUS :: 0x000200000

// Helpers that only turn C into Odin. They allocate nothing: the string lives until the next step, reset or finalize.

column_string :: proc "contextless" (stmt: ^Stmt, i: int) -> string {
	p := column_text(stmt, c.int(i))
	return string(p[:column_bytes(stmt, c.int(i))]) if p != nil else ""
}

value_string :: proc "contextless" (v: ^Value) -> string {
	p := value_text(v)
	return string(p[:value_bytes(v)]) if p != nil else ""
}

bind_string :: proc "contextless" (stmt: ^Stmt, i: int, s: string) -> Result {
	return bind_text(stmt, c.int(i), raw_data(s), c.int(len(s)), TRANSIENT)
}

// Prepares one statement from Odin text. `rest` is what comes after the first statement (empty when there is only one).
prepare :: proc "contextless" (db: ^DB, text: string, flags := Prepare_Flags{}) -> (stmt: ^Stmt, rest: string, r: Result) {
	tail: cstring
	r = prepare_v3(db, cstring(raw_data(text)), c.int(len(text)), flags, &stmt, &tail)
	if tail != nil {
		used := int(uintptr(rawptr(tail)) - uintptr(raw_data(text)))
		rest = text[used:]
	}
	return
}

message :: proc "contextless" (db: ^DB) -> string {
	return string(errmsg(db))
}
