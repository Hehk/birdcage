import pf.Sqlite

Database := [].{
	Command : { sql : Str, params : List(Sqlite.Value) }
	Query(mode, row) : { mode : mode, sql : Str, params : List(Sqlite.Value), parse : List(Sqlite.Value) -> Try(row, [DecodeFailed(Str)]) }

	connection_error : Sqlite.ConnectionError -> [InvalidConnection, DatabaseFailed(Sqlite.Failure)]
	connection_error = |error| match error {
		InvalidConnection => InvalidConnection
		SqliteError(info) => DatabaseFailed(info)
	}

	statement_error : Sqlite.StatementError -> [InvalidStatement, DatabaseFailed(Sqlite.Failure)]
	statement_error = |error| match error {
		InvalidStatement => InvalidStatement
		SqliteError(info) => DatabaseFailed(info)
	}

	ExecuteError : [InvalidConnection, InvalidStatement, DatabaseFailed(Sqlite.Failure), UnexpectedRow]
	execute! : Sqlite.Connection, Command => Try({}, ExecuteError)
	execute! = |db, command| with_statement!(db, command.sql, command.params, done!)

	OneError : [InvalidConnection, InvalidStatement, DatabaseFailed(Sqlite.Failure), DecodeFailed(Str), UnexpectedRow, NotFound]
	one! : Sqlite.Connection, Query([One], row) => Try(row, OneError)
	one! = |db, query| match optional!(db, query)? {
		Some(row) => Ok(row)
		None => Err(NotFound)
	}

	optional! : Sqlite.Connection, Query([One], row) => Try([Some(row), None], [InvalidConnection, InvalidStatement, DatabaseFailed(Sqlite.Failure), DecodeFailed(Str), UnexpectedRow])
	optional! = |db, { sql, params, parse, .. }| with_statement!(
		db,
		sql,
		params,
		|statement| {
			match step!(statement)? {
				Done => Ok(None)
				Row => {
					row = read!(statement, parse)?
					done!(statement)?
					Ok(Some(row))
				}
			}
		},
	)

	ManyError : [InvalidConnection, InvalidStatement, DatabaseFailed(Sqlite.Failure), DecodeFailed(Str)]
	many! : Sqlite.Connection, Query([Many], row) => Try(List(row), ManyError)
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
		statement = Sqlite.prepare!(db, sql).map_err(connection_error)?
		result = use_statement!(statement, params, action!)
		finalized = Sqlite.finalize!(statement)
		match result {
			Ok(value) => {
				finalized.map_err(statement_error)?
				Ok(value)
			}
			Err(error) => Err(error)
		}
	}
}

use_statement! = |statement, params, action!| {
	var $index = 1
	for param in params {
		Sqlite.bind!(statement, $index, param).map_err(Database.statement_error)?
		$index = $index + 1
	}
	action!(statement)
}

step! = |statement| Sqlite.step!(statement).map_err(Database.statement_error)

done! = |statement| match step!(statement)? {
	Done => Ok({})
	Row => Err(UnexpectedRow)
}

read! = |statement, parse| {
	values = Sqlite.row!(statement).map_err(Database.statement_error)?
	Ok(parse(values)?)
}
