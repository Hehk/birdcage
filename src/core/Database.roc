import pf.Sqlite

Database := [].{
	Command : { sql : Str, params : List(Sqlite.Value) }
	Query(mode, row) : { mode : mode, sql : Str, params : List(Sqlite.Value), parse : List(Sqlite.Value) -> Try(row, [DecodeFailed(Str)]) }
	Error : [DatabaseFailed(Sqlite.Error), UnexpectedRow, NotFound, DecodeFailed(Str)]

	execute! : Sqlite.Connection, Command => Try({}, Error)
	execute! = |db, command| with_statement!(db, command.sql, command.params, done!)

	one! : Sqlite.Connection, Query([One], row) => Try(row, Error)
	one! = |db, { sql, params, parse, .. }| with_statement!(
		db,
		sql,
		params,
		|statement| {
			match step!(statement)? {
				Done => Err(NotFound)
				Row => {
					row = read!(statement, parse)?
					done!(statement)?
					Ok(row)
				}
			}
		},
	)

	many! : Sqlite.Connection, Query([Many], row) => Try(List(row), Error)
	many! = |db, { sql, params, parse, .. }| with_statement!(
		db,
		sql,
		params,
		|statement| {
			var $rows = []
			while step!(statement)? == Row {
				$rows = $rows.append(read!(statement, parse)?)
			}
			Ok($rows)
		},
	)

	with_statement! = |db, sql, params, action!| {
		statement = Sqlite.prepare!(db, sql).map_err(|error| DatabaseFailed(error))?
		result = use_statement!(statement, params, action!)
		finalized = Sqlite.finalize!(statement)
		match result {
			Ok(value) => {
				finalized.map_err(|error| DatabaseFailed(error))?
				Ok(value)
			}
			Err(error) => Err(error)
		}
	}
}

use_statement! = |statement, params, action!| {
	var $index = 1
	for param in params {
		Sqlite.bind!(statement, $index, param).map_err(|error| DatabaseFailed(error))?
		$index = $index + 1
	}
	action!(statement)
}

step! = |statement| Sqlite.step!(statement).map_err(|error| DatabaseFailed(error))

done! = |statement| match step!(statement)? {
	Done => Ok({})
	Row => Err(UnexpectedRow)
}

read! = |statement, parse| {
	values = Sqlite.row!(statement).map_err(|error| DatabaseFailed(error))?
	Ok(parse(values)?)
}
