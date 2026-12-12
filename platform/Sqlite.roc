Sqlite := [].{
	Connection : U64
	Statement : U64
	Step : [Row, Done]
	Failure : { code : I32, detail : Str }
	ConnectionError : [InvalidConnection, SqliteError(Failure)]
	StatementError : [InvalidStatement, SqliteError(Failure)]

	version! : () => Str
	open! : Str => Try(Connection, [SqliteError(Failure)])
	begin_immediate! : Connection => Try({}, ConnectionError)
	enable_wal! : Connection => Try({}, ConnectionError)
	exec! : Connection, Str => Try({}, ConnectionError)
	close! : Connection => Try({}, ConnectionError)
	prepare! : Connection, Str => Try(Statement, ConnectionError)
	bind_text! : Statement, I32, Str => Try({}, StatementError)
	step! : Statement => Try(Step, StatementError)
	column_text! : Statement, I32 => Try(Str, StatementError)
	finalize! : Statement => Try({}, StatementError)
}
