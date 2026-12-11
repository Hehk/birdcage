CREATE TABLE schema_migrations (
    number INTEGER PRIMARY KEY CHECK (number > 0),
    name TEXT NOT NULL UNIQUE,
    applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
) STRICT;

CREATE TABLE worker_sessions (
    id TEXT PRIMARY KEY NOT NULL,
    auto_title TEXT NOT NULL DEFAULT '',
    title TEXT,
    summary TEXT NOT NULL DEFAULT '',
    deleted_at TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
) STRICT;

CREATE TABLE worker_session_events (
    event_id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL REFERENCES worker_sessions(id),
    kind TEXT NOT NULL,
    content TEXT,
    tool TEXT,
    call_id TEXT,
    arguments TEXT,
    source_chat_event_id INTEGER REFERENCES chat_events(id),
    turn_id INTEGER REFERENCES worker_session_events(event_id),
    tool_call_event_id INTEGER REFERENCES worker_session_events(event_id),
    parent_id INTEGER REFERENCES worker_session_events(event_id),
    created_at TEXT NOT NULL
) STRICT;

CREATE TABLE chat_events (
    id INTEGER PRIMARY KEY,
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    worker_outcome_event_id INTEGER UNIQUE REFERENCES worker_session_events(event_id),
    routed INTEGER NOT NULL DEFAULT 0 CHECK (routed IN (0, 1)),
    source_chat_event_id INTEGER REFERENCES chat_events(id),
    router_turn_kind TEXT,
    created_at TEXT NOT NULL
) STRICT;

CREATE INDEX session_event_order ON worker_session_events(session_id, event_id);
CREATE INDEX worker_inbox ON worker_session_events(session_id, event_id)
    WHERE kind = 'message_received' AND parent_id IS NULL;
CREATE INDEX worker_event_parent ON worker_session_events(parent_id) WHERE parent_id IS NOT NULL;
CREATE INDEX worker_turn_events ON worker_session_events(turn_id) WHERE turn_id IS NOT NULL;
CREATE UNIQUE INDEX worker_terminal_event ON worker_session_events(turn_id) WHERE kind = 'turn_finished';
