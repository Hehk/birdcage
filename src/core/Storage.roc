import pf.Sqlite

Storage := { db : Sqlite.Connection }.{
	Error : [DatabaseFailed(Sqlite.Error), NotFound, UnexpectedRow]

	open! : Str => Try(Storage, Error)
	open! = |path| {
		db = Sqlite.open!(path).map_err(|error| DatabaseFailed(error))?
		match initialize!(db) {
			Ok({}) => Ok(Storage.{ db })
			Err(error) => {
				_ = Sqlite.close!(db)
				Err(error)
			}
		}
	}

	close! : Storage => Try({}, Error)
	close! = |Storage.{ db }| Sqlite.close!(db).map_err(|error| DatabaseFailed(error))

	add_session! : Storage, Str => Try({}, Error)
	add_session! = |Storage.{ db }, id| execute!(db, "INSERT INTO worker_sessions (id) VALUES (?1)", [id])

	start_turn! : Storage, Str, Str, Str => Try(Str, Error)
	start_turn! = |Storage.{ db }, session, message, payload| transaction!(
		db,
		|| {
			source = insert_id!(db, "INSERT INTO chat_messages (role, content) VALUES ('user', ?1) RETURNING CAST(id AS TEXT)", [message])?
			route = insert_id!(db, "INSERT INTO router_events (source_chat_message_id) VALUES (?1) RETURNING CAST(id AS TEXT)", [source])?
			input = insert_id!(db, "INSERT INTO worker_session_events (session_id, payload, router_event_id) VALUES (?1, ?2, ?3) RETURNING CAST(event_id AS TEXT)", [session, payload, route])?
			turn = insert_id!(db, "INSERT INTO worker_turns (session_id) VALUES (?1) RETURNING CAST(id AS TEXT)", [session])?
			execute!(db, "INSERT INTO worker_turn_inputs (input_event_id, turn_id) VALUES (?1, ?2)", [input, turn])?
			Ok(turn)
		},
	)

	record_turn_answer! : Storage, Str, Str => Try({}, Error)
	record_turn_answer! = |Storage.{ db }, turn, answer| transaction!(
		db,
		|| {
			outcome = insert_id!(db, "INSERT INTO worker_outcomes (turn_id, answer) VALUES (?1, ?2) RETURNING CAST(id AS TEXT)", [turn, answer])?
			execute!(db, "INSERT INTO chat_messages (role, content, worker_outcome_id) VALUES ('assistant', ?1, ?2)", [answer, outcome])
		},
	)

	append_events! : Storage, Str, List(Str) => Try({}, Error)
	append_events! = |Storage.{ db }, id, events| transaction!(
		db,
		|| {
			require_session!(db, id)?
			insert_events!(db, id, events)
		},
	)

	load_events! : Storage, Str => Try(List(Str), Error)
	load_events! = |Storage.{ db }, id| {
		require_session!(db, id)?
		# Keep queued inputs out of model context even if the schema changes.
		query!(db, "SELECT payload FROM worker_session_events AS event WHERE session_id = ?1 AND (router_event_id IS NULL OR EXISTS (SELECT 1 FROM worker_turn_inputs WHERE input_event_id = event.event_id)) ORDER BY event_id", [id])
	}

	list_sessions! : Storage => Try(List(Str), Error)
	list_sessions! = |Storage.{ db }| query!(db, "SELECT id FROM worker_sessions", [])
	error_message : Error -> Str
	error_message = |error| match error {
		NotFound => "Session not found"
		UnexpectedRow => "Unexpected SQLite row"
		DatabaseFailed(InvalidConnection) => "Invalid SQLite connection"
		DatabaseFailed(InvalidStatement) => "Invalid SQLite statement"
		DatabaseFailed(SqliteError({ code, detail })) => "SQLite ${Str.inspect(code)}: ${detail}"
	}
}

initialize! : Sqlite.Connection => Try({}, Storage.Error)
initialize! = |db| {
	Sqlite.exec!(db, "PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 2000; PRAGMA journal_mode = WAL;").map_err(|error| DatabaseFailed(error))?
	transaction!(
		db,
		|| {
			legacy = query!(db, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name IN ('sessions', 'session_events')", [])?
			if !legacy.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE sessions RENAME TO worker_sessions; ALTER TABLE session_events RENAME TO worker_session_events;").map_err(|error| DatabaseFailed(error))?
			}
			Sqlite.exec!(db, schema).map_err(|error| DatabaseFailed(error))?
			columns = query!(db, "SELECT name FROM pragma_table_info('worker_session_events') WHERE name = 'router_event_id'", [])?
			if columns.is_empty() {
				Sqlite.exec!(db, "ALTER TABLE worker_session_events ADD COLUMN router_event_id INTEGER REFERENCES router_events(id)").map_err(|error| DatabaseFailed(error))?
			}
			Ok({})
		},
	)
}

# TODO: Revisit the split between worker events, turns, consumed inputs, and outcomes.
# Prefer a simpler event table and let Roc interpret it if we can still prevent
# double consumption and trace a visible reply back to its original message.
schema : Str
schema = Str.join_with(
	[
		"CREATE TABLE IF NOT EXISTS worker_sessions (id TEXT PRIMARY KEY NOT NULL) STRICT;",
		"CREATE TABLE IF NOT EXISTS worker_session_events (",
		"  event_id INTEGER PRIMARY KEY,",
		"  session_id TEXT NOT NULL REFERENCES worker_sessions(id),",
		"  payload TEXT NOT NULL CHECK (json_valid(payload))",
		") STRICT;",
		"CREATE INDEX IF NOT EXISTS session_event_order ON worker_session_events(session_id, event_id);",
		"CREATE TABLE IF NOT EXISTS worker_turns (id INTEGER PRIMARY KEY, session_id TEXT NOT NULL REFERENCES worker_sessions(id)) STRICT;",
		"CREATE TABLE IF NOT EXISTS worker_turn_inputs (input_event_id INTEGER PRIMARY KEY REFERENCES worker_session_events(event_id), turn_id INTEGER NOT NULL REFERENCES worker_turns(id)) STRICT;",
		"CREATE TABLE IF NOT EXISTS worker_outcomes (id INTEGER PRIMARY KEY, turn_id INTEGER NOT NULL UNIQUE REFERENCES worker_turns(id), answer TEXT NOT NULL) STRICT;",
		"CREATE TABLE IF NOT EXISTS chat_messages (id INTEGER PRIMARY KEY, role TEXT NOT NULL, content TEXT NOT NULL, worker_outcome_id INTEGER UNIQUE REFERENCES worker_outcomes(id)) STRICT;",
		"CREATE TABLE IF NOT EXISTS router_events (id INTEGER PRIMARY KEY, source_chat_message_id INTEGER NOT NULL UNIQUE REFERENCES chat_messages(id)) STRICT;",
	],
	"\n",
)

transaction! : Sqlite.Connection, (() => Try(a, Storage.Error)) => Try(a, Storage.Error)
transaction! = |db, action!| {
	Sqlite.exec!(db, "BEGIN IMMEDIATE").map_err(|error| DatabaseFailed(error))?
	result = match action!() {
		Ok(value) => match Sqlite.exec!(db, "COMMIT") {
			Ok({}) => Ok(value)
			Err(error) => Err(DatabaseFailed(error))
		}
		Err(error) => Err(error)
	}
	match result {
		Ok(value) => Ok(value)
		Err(error) => {
			Sqlite.exec!(db, "ROLLBACK").map_err(|rollback| DatabaseFailed(rollback))?
			Err(error)
		}
	}
}

with_statement! : Sqlite.Connection, Str, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(a, Storage.Error)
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

use_statement! : Sqlite.Statement, List(Str), (Sqlite.Statement => Try(a, Storage.Error)) => Try(a, Storage.Error)
use_statement! = |statement, params, action!| {
	var $index = 1
	for param in params {
		Sqlite.bind_text!(statement, $index, param).map_err(|error| DatabaseFailed(error))?
		$index = $index + 1
	}
	action!(statement)
}

execute! : Sqlite.Connection, Str, List(Str) => Try({}, Storage.Error)
execute! = |db, sql, params| with_statement!(
	db,
	sql,
	params,
	|statement| {
		step = Sqlite.step!(statement).map_err(|error| DatabaseFailed(error))?
		match step {
			Done => Ok({})
			Row => Err(UnexpectedRow)
		}
	},
)

query! : Sqlite.Connection, Str, List(Str) => Try(List(Str), Storage.Error)
query! = |db, sql, params| with_statement!(db, sql, params, |statement| rows!(statement, []))

insert_id! : Sqlite.Connection, Str, List(Str) => Try(Str, Storage.Error)
insert_id! = |db, sql, params| match query!(db, sql, params)? {
	[id] => Ok(id)
	_ => Err(UnexpectedRow)
}

rows! : Sqlite.Statement, List(Str) => Try(List(Str), Storage.Error)
rows! = |statement, rows| {
	step = Sqlite.step!(statement).map_err(|error| DatabaseFailed(error))?
	match step {
		Done => Ok(rows)
		Row => {
			text = Sqlite.column_text!(statement, 0).map_err(|error| DatabaseFailed(error))?
			rows!(statement, rows.append(text))
		}
	}
}

require_session! : Sqlite.Connection, Str => Try({}, Storage.Error)
require_session! = |db, id| {
	matches = query!(db, "SELECT id FROM worker_sessions WHERE id = ?1", [id])?
	if matches.is_empty() {
		Err(NotFound)
	} else {
		Ok({})
	}
}

insert_events! : Sqlite.Connection, Str, List(Str) => Try({}, Storage.Error)
insert_events! = |db, id, events| {
	for event in events {
		execute!(db, "INSERT INTO worker_session_events (session_id, payload) VALUES (?1, ?2)", [id, event])?
	}
	Ok({})
}
