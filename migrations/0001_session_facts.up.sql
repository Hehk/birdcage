CREATE TABLE schema_migrations (
    number INTEGER PRIMARY KEY CHECK (number > 0),
    name TEXT NOT NULL UNIQUE,
    applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
) STRICT;

CREATE TABLE events (
    event_id INTEGER PRIMARY KEY CHECK (event_id > 0),
    created_at TEXT NOT NULL,
    version INTEGER NOT NULL CHECK (version > 0),
    data TEXT NOT NULL CHECK (json_valid(data))
) STRICT;

CREATE TRIGGER immutable_event_update BEFORE UPDATE ON events
BEGIN
    SELECT RAISE(ABORT, 'Events are immutable');
END;

CREATE TRIGGER immutable_event_delete BEFORE DELETE ON events
BEGIN
    SELECT RAISE(ABORT, 'Events are immutable');
END;

CREATE TABLE sessions (
    id TEXT PRIMARY KEY NOT NULL,
    kind TEXT NOT NULL CHECK (kind = CASE id WHEN 'router' THEN 'router' ELSE 'worker' END),
    title TEXT,
    auto_title TEXT NOT NULL DEFAULT '',
    summary TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    deleted_at TEXT,
    activity INTEGER NOT NULL DEFAULT 0,
    pending_input_id INTEGER,
    open_turn_id INTEGER,
    CHECK (open_turn_id IS NULL OR pending_input_id IS NOT NULL),
    FOREIGN KEY (id, pending_input_id) REFERENCES session_messages(session_id, event_id),
    FOREIGN KEY (id, open_turn_id) REFERENCES turns(session_id, turn_id)
) STRICT;

CREATE INDEX pending_sessions ON sessions(id) WHERE pending_input_id IS NOT NULL;
CREATE INDEX session_list ON sessions((kind = 'router') DESC, activity DESC, id) WHERE deleted_at IS NULL;

CREATE TABLE session_event_index (
    event_id INTEGER PRIMARY KEY REFERENCES events(event_id),
    session_id TEXT NOT NULL REFERENCES sessions(id),
    UNIQUE (session_id, event_id)
) STRICT;

CREATE TABLE turns (
    turn_id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL,
    input_id INTEGER NOT NULL UNIQUE,
    tail_id INTEGER NOT NULL,
    end_id INTEGER UNIQUE CHECK (end_id = tail_id),
    outcome TEXT CHECK (outcome IN ('succeeded', 'failed')),
    CHECK ((end_id IS NULL) = (outcome IS NULL)),
    UNIQUE (session_id, turn_id),
    FOREIGN KEY (session_id, turn_id) REFERENCES session_event_index(session_id, event_id),
    FOREIGN KEY (session_id, input_id) REFERENCES session_event_index(session_id, event_id),
    FOREIGN KEY (session_id, tail_id) REFERENCES session_event_index(session_id, event_id)
) STRICT;

CREATE UNIQUE INDEX one_open_turn ON turns(session_id) WHERE end_id IS NULL;

CREATE TABLE session_messages (
    event_id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('message_received', 'user', 'assistant', 'turn_failed')),
    message_role TEXT CHECK (message_role IN ('user', 'worker')),
    phase TEXT CHECK (phase IS NULL OR (kind = 'assistant' AND phase IN ('commentary', 'final_answer'))),
    content TEXT NOT NULL,
    turn_id INTEGER,
    source_event_id INTEGER REFERENCES session_messages(event_id),
    CHECK ((kind = 'message_received') = (message_role IS NOT NULL)),
    CHECK (kind = 'message_received' OR source_event_id IS NULL),
    CHECK ((kind IN ('assistant', 'turn_failed')) = (turn_id IS NOT NULL)),
    UNIQUE (session_id, event_id),
    FOREIGN KEY (session_id, event_id) REFERENCES session_event_index(session_id, event_id),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id)
) STRICT;

CREATE INDEX message_sources ON session_messages(source_event_id) WHERE source_event_id IS NOT NULL;
CREATE INDEX turn_messages ON session_messages(turn_id, event_id) WHERE turn_id IS NOT NULL;

CREATE TABLE reasoning_items (
    event_id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL,
    turn_id INTEGER NOT NULL,
    content TEXT NOT NULL,
    FOREIGN KEY (session_id, event_id) REFERENCES session_event_index(session_id, event_id),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id)
) STRICT;

CREATE INDEX session_reasoning ON reasoning_items(session_id, event_id);

CREATE TABLE tool_calls (
    event_id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL,
    turn_id INTEGER NOT NULL,
    call_id TEXT NOT NULL CHECK (length(trim(call_id)) > 0),
    source TEXT NOT NULL,
    FOREIGN KEY (session_id, event_id) REFERENCES session_event_index(session_id, event_id),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id)
) STRICT;

CREATE INDEX session_calls ON tool_calls(session_id, event_id);
CREATE INDEX turn_calls ON tool_calls(turn_id, event_id);

CREATE TABLE tool_results (
    call_event_id INTEGER PRIMARY KEY REFERENCES tool_calls(event_id),
    event_id INTEGER NOT NULL UNIQUE REFERENCES session_event_index(event_id),
    output TEXT NOT NULL
) STRICT;
