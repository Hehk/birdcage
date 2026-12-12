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
	Value : [Integer(I64), Real(F64), Text(Str), Blob(List(U8)), Null]
	bind! : Statement, I32, Value => Try({}, StatementError)

	Step : [Row, Done]
	step! : Statement => Try(Step, StatementError)
	row! : Statement => Try(List(Value), StatementError)
	column_text! : Statement, I32 => Try(Str, StatementError)
	finalize! : Statement => Try({}, StatementError)
}
