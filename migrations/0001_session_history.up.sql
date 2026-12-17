CREATE TABLE schema_migrations (
    number INTEGER PRIMARY KEY CHECK (number > 0),
    name TEXT NOT NULL UNIQUE,
    applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
) STRICT;

CREATE TABLE sessions (
    id TEXT PRIMARY KEY NOT NULL,
    kind TEXT NOT NULL CHECK (kind = CASE id WHEN 'router' THEN 'router' ELSE 'worker' END),
    title TEXT,
    auto_title TEXT NOT NULL,
    summary TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    deleted_at TEXT
) STRICT;

CREATE TABLE session_events (
    event_id INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL REFERENCES sessions(id),
    kind TEXT NOT NULL CHECK (kind IN (
        'session_state', 'user', 'message_received', 'turn_started',
        'assistant', 'reasoning', 'tool_call', 'tool_result', 'turn_succeeded', 'turn_failed'
    )),
    message_role TEXT CHECK (message_role IN ('user', 'worker')),
    phase TEXT CHECK (phase IS NULL OR (kind = 'assistant' AND phase IN ('commentary', 'final_answer'))),
    content TEXT,
    tool TEXT,
    call_id TEXT,
    arguments TEXT,
    source_event_id INTEGER REFERENCES session_events(event_id),
    turn_id INTEGER REFERENCES session_events(event_id),
    tool_call_event_id INTEGER REFERENCES session_events(event_id),
    parent_id INTEGER REFERENCES session_events(event_id),
    created_at TEXT NOT NULL,
    CHECK ((kind = 'message_received') = (message_role IS NOT NULL)),
    CHECK ((kind IN ('session_state', 'user', 'message_received', 'turn_started')) = (turn_id IS NULL)),
    CHECK ((turn_id IS NULL) = (parent_id IS NULL)),
    CHECK ((kind IN ('turn_started', 'tool_call', 'turn_succeeded')) = (content IS NULL)),
    CHECK (kind != 'turn_started' OR source_event_id IS NOT NULL),
    CHECK ((kind = 'tool_result') = (tool_call_event_id IS NOT NULL))
) STRICT;

CREATE TRIGGER immutable_event_update BEFORE UPDATE ON session_events
BEGIN
    SELECT RAISE(ABORT, 'Session events are immutable');
END;

CREATE TRIGGER immutable_event_delete BEFORE DELETE ON session_events
BEGIN
    SELECT RAISE(ABORT, 'Session events are immutable');
END;

-- The log owns session metadata. Project it in the same statement as the append.
CREATE TRIGGER project_session_state AFTER INSERT ON session_events
WHEN NEW.kind = 'session_state'
BEGIN
    INSERT INTO sessions (id, kind, title, auto_title, summary, created_at, updated_at, deleted_at)
    VALUES (NEW.session_id, json_extract(NEW.content, '$.kind'), json_extract(NEW.content, '$.title'),
            json_extract(NEW.content, '$.auto_title'), json_extract(NEW.content, '$.summary'),
            json_extract(NEW.content, '$.created_at'), json_extract(NEW.content, '$.updated_at'),
            json_extract(NEW.content, '$.deleted_at'))
    ON CONFLICT(id) DO UPDATE SET title = excluded.title, auto_title = excluded.auto_title,
        summary = excluded.summary, updated_at = excluded.updated_at, deleted_at = excluded.deleted_at;
END;

CREATE VIEW session_snapshots AS
SELECT s.*, json_object('kind', kind, 'title', title, 'auto_title', auto_title,
       'summary', summary, 'created_at', created_at, 'updated_at', updated_at,
       'deleted_at', deleted_at) AS payload
FROM sessions s;

CREATE INDEX session_event_order ON session_events(session_id, event_id);
CREATE INDEX activity_order ON session_events(session_id, event_id)
    WHERE kind != 'session_state';
CREATE INDEX inbox ON session_events(session_id, event_id) WHERE kind = 'message_received';
CREATE INDEX turn_starts ON session_events(session_id, event_id) WHERE kind = 'turn_started';
CREATE INDEX turn_events ON session_events(turn_id) WHERE turn_id IS NOT NULL;
CREATE UNIQUE INDEX tool_result ON session_events(tool_call_event_id) WHERE kind = 'tool_result';
CREATE UNIQUE INDEX terminal_event ON session_events(turn_id) WHERE kind IN ('turn_succeeded', 'turn_failed');
CREATE UNIQUE INDEX turn_opening ON session_events(source_event_id) WHERE kind = 'turn_started';
CREATE INDEX session_outcomes ON session_events(session_id, event_id) WHERE kind IN ('turn_succeeded', 'turn_failed');

CREATE VIEW session_activity AS
SELECT * FROM session_events WHERE kind != 'session_state';

CREATE VIEW turns AS
SELECT t.session_id, t.event_id AS turn_id, t.source_event_id AS input_id, f.event_id AS end_id
FROM session_events t LEFT JOIN session_events f
    ON f.turn_id = t.event_id AND f.kind IN ('turn_succeeded', 'turn_failed')
WHERE t.kind = 'turn_started';

-- A turn can only finish with an empty inbox. The first receipt after it opens the next turn.
CREATE VIEW pending_turns AS
SELECT s.id AS session_id, m.event_id AS input_id, m.message_role, m.content, t.event_id AS turn_id
FROM sessions s JOIN session_events m ON m.event_id = (
    SELECT min(event_id) FROM session_events
    WHERE session_id = s.id AND kind = 'message_received' AND event_id > coalesce((
        SELECT max(event_id) FROM session_events
        WHERE session_id = s.id AND kind IN ('turn_succeeded', 'turn_failed')
    ), 0)
)
LEFT JOIN session_events t ON t.kind = 'turn_started' AND t.source_event_id = m.event_id;
