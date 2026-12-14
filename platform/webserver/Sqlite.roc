Sqlite := [].{
	version! : () => Str

	Connection : U64
	Failure : { code : I32, detail : Str }
	open! : Str => Try(Connection, [SqliteError(Failure)])

	ConnectionError : [InvalidConnection, SqliteError(Failure)]
	begin_immediate! : Connection => Try({}, ConnectionError)
	enable_wal! : Connection => Try({}, ConnectionError)
	exec! : Connection, Str => Try({}, ConnectionError)
	close! : Connection => Try({}, ConnectionError)

	Statement : U64
	prepare! : Connection, Str => Try(Statement, ConnectionError)

	StatementError : [InvalidStatement, SqliteError(Failure)]
	bind_text! : Statement, I32, Str => Try({}, StatementError)

	Step : [Row, Done]
	step! : Statement => Try(Step, StatementError)
	column_text! : Statement, I32 => Try(Str, StatementError)
	finalize! : Statement => Try({}, StatementError)
}
