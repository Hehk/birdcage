import pf.Sqlite
import Database

Migrations := [].{
	Target : [Latest, RequireLatest, DownTo(U64)]
	Action : [Sql(Str), Rebuild(Str), Run(Sqlite.Connection => Try({}, Sqlite.ConnectionError))]
	Entry : { number : U64, name : Str, up : Action, down : [Sql(Str), Rebuild(Str), Run(Sqlite.Connection => Try({}, Sqlite.ConnectionError)), Irreversible(Str)] }
	Applied : { number : U64, name : Str }
	Change : { number : U64, name : Str, direction : [Up, Down], action : Action }

	Error : [MigrationFailed(Str), InvalidConnection, InvalidStatement, DatabaseFailed(Sqlite.Failure), DecodeFailed(Str), UnexpectedRow]

	applied! : Sqlite.Connection => Try(List(Applied), Error)
	applied! = |db| {
		# The ledger doesn't exist until the first migration runs.
		objects = Database.many!(
			db,
			{
				mode: Many,
				sql: "SELECT type, name FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*'",
				params: [],
				parse: |row| match row {
					[Text(kind), Text(name)] => Ok((kind, name))
					_ => Err(DecodeFailed("sqlite_schema.name"))
				},
			},
		)?
		if objects.is_empty() {
			return Ok([])
		}
		if !objects.contains(("table", "schema_migrations")) {
			return Err(MigrationFailed("Unsupported unversioned database. Stop the server, move the entire sessions directory aside, and start with a fresh directory."))
		}
		rows = Database.many!(
			db,
			{
				mode: Many,
				sql: "SELECT number, name FROM schema_migrations ORDER BY number",
				params: [],
				parse: |row| match row {
					[Integer(n), Text(name)] => Ok({ number: n.to_u64_try().map_err(|_| DecodeFailed("schema_migrations.number"))?, name })
					_ => Err(DecodeFailed("schema_migrations"))
				},
			},
		)?
		if rows.is_empty() {
			return Err(MigrationFailed("Migration ledger is missing its baseline"))
		}
		Ok(rows)
	}

	apply! : Sqlite.Connection, Change => Try({}, Error)
	apply! = |db, change| {
		result = match change.action {
			Sql(sql) | Rebuild(sql) => Sqlite.exec!(db, sql)
			Run(run!) => run!(db)
		}
		result.map_err(Database.connection_error)?
		number = change.number.to_i64_try().map_err(|_| MigrationFailed("Migration number out of range"))?
		sql = match change.direction {
			Up => "INSERT INTO schema_migrations (number, name) VALUES (?1, ?2)"
			Down => "DELETE FROM schema_migrations WHERE number = ?1 AND name = ?2"
		}
		Database.execute!(db, { sql, params: [Integer(number), Text(change.name)] })?
		violations = Database.many!(
			db,
			{
				mode: Many,
				sql: "PRAGMA foreign_key_check",
				params: [],
				parse: |row| match row {
					[Text(table), ..] => Ok(table)
					_ => Err(DecodeFailed("foreign_key_check"))
				},
			},
		)?
		match violations {
			[] => Ok({})
			[table, ..] => Err(MigrationFailed("Foreign key check failed for ${table}"))
		}
	}

	plan : List(Entry), List(Applied), Target -> Try(List(Change), Str)
	plan = |entries, applied, target| {
		match (entries.first(), applied.first()) {
			(Ok(baseline), Ok(first)) if first.number == 1 and first.name != baseline.name => return Err("Incompatible database baseline. Stop the server, move the entire sessions directory aside, and start with a fresh directory.")
			_ => {}
		}
		current = applied.len()
		if current > entries.len() {
			return Err("Database has migrations unknown to this binary")
		}
		var $next : U64
		var $next = 1
		var $names = []
		var $changes = []
		for entry in entries {
			if entry.number != $next or entry.name.is_empty() or $names.contains(entry.name) {
				return Err("Invalid migration registry at ${Str.inspect($next)}")
			}
			$next = $next + 1
			$names = $names.append(entry.name)
			match applied.get(entry.number - 1) {
				Ok(row) if row != { number: entry.number, name: entry.name } => return Err("Migration history mismatch at ${Str.inspect(entry.number)}: expected ${entry.name}")
				_ => {}
			}
			match target {
				Latest if entry.number > current => {
					$changes = $changes.append({ number: entry.number, name: entry.name, direction: Up, action: entry.up })
				}
				DownTo(n) if n < entry.number and entry.number <= current => {
					action : Action
					action = match entry.down {
						Sql(sql) => Sql(sql)
						Rebuild(sql) => Rebuild(sql)
						Run(run!) => Run(run!)
						Irreversible(reason) => return Err("Cannot revert ${Str.inspect(entry.number)} ${entry.name}: ${reason}. Restore a pre-upgrade backup instead.")
					}
					$changes = [{ number: entry.number, name: entry.name, direction: Down, action }].concat($changes)
				}
				_ => {}
			}
		}
		match target {
			RequireLatest if current < entries.len() => Err("Database has pending migrations. Run `birdcage-server migrate up` before rebuilding.")
			DownTo(n) if n == 0 or n > current => Err("Downgrade target must be an applied version")
			_ => Ok($changes)
		}
	}
}

expect {
	entries = [
		{ number: 1, name: "baseline", up: Sql(""), down: Sql("") },
		{ number: 2, name: "next", up: Sql(""), down: Sql("") },
	]
	baseline = { number: 1, name: "baseline" }
	plan = |applied| Migrations.plan(entries, applied, RequireLatest).map_ok(|changes| changes.len())
	plan([]).is_err() and
		plan([baseline]).is_err() and
			plan([baseline, { number: 2, name: "next" }]) == Ok(0)
}
