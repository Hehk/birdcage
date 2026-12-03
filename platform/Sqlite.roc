Sqlite := [].{
	Connection : U64
	Statement : U64
	Step : [Row, Done]
	Error : [InvalidConnection, InvalidStatement, SqliteError({ code : I32, detail : Str })]

	version! : () => Try(Str, [DatabaseFailed(Str)])
	open! : Str => Try(Connection, Error)
	begin_immediate! : Connection => Try({}, Error)
	enable_wal! : Connection => Try({}, Error)
	exec! : Connection, Str => Try({}, Error)
	close! : Connection => Try({}, Error)
	prepare! : Connection, Str => Try(Statement, Error)
	bind_text! : Statement, I32, Str => Try({}, Error)
	step! : Statement => Try(Step, Error)
	column_text! : Statement, I32 => Try(Str, Error)
	finalize! : Statement => Try({}, Error)
}
