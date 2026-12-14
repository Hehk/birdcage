import pf.Sqlite

Migrations := [].{
	Target : [Latest, DownTo(U64)]
	Action : [Sql(Str), Rebuild(Str), Run(Sqlite.Connection => Try({}, Sqlite.ConnectionError))]
	Entry : { number : U64, name : Str, up : Action, down : [Sql(Str), Rebuild(Str), Run(Sqlite.Connection => Try({}, Sqlite.ConnectionError)), Irreversible(Str)] }
	Applied : { number : Str, name : Str }
	Change : { number : U64, name : Str, direction : [Up, Down], action : Action }

	plan : List(Entry), List(Applied), Target -> Try(List(Change), Str)
	plan = |entries, applied, target| {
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
				Ok(row) if row != { number: Str.inspect(entry.number), name: entry.name } => return Err("Migration history mismatch at ${Str.inspect(entry.number)}: expected ${entry.name}")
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
			DownTo(n) if n == 0 or n > current => Err("Downgrade target must be an applied version")
			_ => Ok($changes)
		}
	}
}
