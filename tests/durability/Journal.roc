import pf.Sqlite

Journal := [].{
	Failure : [Violation(Str), Fixture(Str)]
	Received : { id : I64, content : Str }
	Snapshot : { received : List(Received), open_turn_id : I64 }

	empty : Snapshot
	empty = { received: [], open_turn_id: 0 }

	read! : Sqlite.Connection => Try(Snapshot, Failure)
	read! = |db| {
		# Read all tables at one WAL snapshot while the server may still be committing.
		Sqlite.exec!(db, "BEGIN").map_err(fixture)?
		result = snapshot!(db)
		ended = Sqlite.exec!(db, "ROLLBACK").map_err(fixture)
		value = result?
		ended?
		Ok(value)
	}

	fixture = |error| Fixture("SQLite: ${Str.inspect(error)}")
}

snapshot! : Sqlite.Connection => Try(Journal.Snapshot, Journal.Failure)
snapshot! = |db| {
	receipts = rows!(
		db,
		\\SELECT event_id, json_extract(data, '$.payload.content') FROM events
		\\WHERE json_extract(data, '$.payload.session_id') = 'router'
		\\  AND json_extract(data, '$.kind') = 'UserReceived' ORDER BY event_id
	)?
	var $received = []
	for row in receipts {
		match row {
			[Integer(id), Text(content)] => {
				$received = $received.append({ id, content })
			}
			_ => return Err(Violation("invalid router UserReceived row: ${Str.inspect(row)}"))
		}
	}
	messages = rows!(
		db,
		\\SELECT event_id, kind, message_role, content FROM session_messages
		\\WHERE session_id = 'router' ORDER BY event_id
	)?
	expected_messages = $received.map(|{ id, content }| [Integer(id), Text("message_received"), Text("user"), Text(content)])
	exact("router session_messages", expected_messages, messages)?

	pending = match $received.first() {
		Ok({ id, .. }) => Integer(id)
		Err(_) => Null
	}
	lifecycle = rows!(
		db,
		\\SELECT event_id, json_extract(data, '$.kind'), json_extract(data, '$.payload.input_id') FROM events
		\\WHERE json_extract(data, '$.payload.session_id') = 'router'
		\\  AND json_extract(data, '$.kind') IN ('TurnStarted', 'TurnSucceeded', 'TurnFailed') ORDER BY event_id
	)?
	# A receipt can commit before the first TurnStarted. The later snapshot must then see both.
	(open_turn_id, turn_ref, expected_turns) = match lifecycle {
		[] => (0, Null, [])
		[[Integer(id), Text("TurnStarted"), Integer(input)]] if pending == Integer(input) and id > input =>
			(id, Integer(id), [[Integer(id), Integer(input), Integer(input), Null, Null]])
		_ => return Err(Violation("expected at most one unfinished router turn for input ${Str.inspect(pending)}, got ${Str.inspect(lifecycle)}"))
	}
	turns = rows!(db, "SELECT turn_id, input_id, tail_id, end_id, outcome FROM turns WHERE session_id = 'router' ORDER BY turn_id")?
	exact("router turns (turn_id, input_id, tail_id, end_id, outcome)", expected_turns, turns)?
	work = rows!(db, "SELECT pending_input_id, open_turn_id FROM sessions WHERE id = 'router'")?
	exact("router sessions (pending_input_id, open_turn_id)", [[pending, turn_ref]], work)?
	Ok({ received: $received, open_turn_id })
}

exact = |label, expected, actual| if expected == actual {
	Ok({})
} else {
	Err(Violation("${label}: expected ${Str.inspect(expected)}, got ${Str.inspect(actual)}"))
}

rows! : Sqlite.Connection, Str => Try(List(List(Sqlite.Value)), Journal.Failure)
rows! = |db, sql| {
	statement = Sqlite.prepare!(db, sql).map_err(Journal.fixture)?
	result = read_rows!(statement)
	finalized = Sqlite.finalize!(statement).map_err(Journal.fixture)
	values = result?
	finalized?
	Ok(values)
}

read_rows! = |statement| {
	var $rows = []
	while Sqlite.step!(statement).map_err(Journal.fixture)? == Row {
		$rows = $rows.append(Sqlite.row!(statement).map_err(Journal.fixture)?)
	}
	Ok($rows)
}
