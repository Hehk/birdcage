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
        'session_state', 'user', 'message_received', 'turn_started', 'input_attached',
        'assistant', 'answer', 'reasoning', 'tool_call', 'tool_result', 'turn_finished'
    )),
    message_role TEXT CHECK (message_role IN ('user', 'worker')),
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
    CHECK ((kind IN ('turn_started', 'input_attached', 'tool_call')) = (content IS NULL)),
    CHECK (kind != 'input_attached' OR source_event_id IS NOT NULL),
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

INSERT INTO session_events (session_id, kind, content, created_at)
SELECT 'router', 'session_state',
       json_object('kind', 'router', 'title', 'Router', 'auto_title', '', 'summary', '',
                   'created_at', stamp, 'updated_at', stamp, 'deleted_at', NULL), stamp
FROM (SELECT strftime('%Y-%m-%dT%H:%M:%fZ', 'now') AS stamp);

CREATE VIEW session_snapshots AS
SELECT s.*, json_object('kind', kind, 'title', title, 'auto_title', auto_title,
       'summary', summary, 'created_at', created_at, 'updated_at', updated_at,
       'deleted_at', deleted_at) AS payload
FROM sessions s;

CREATE INDEX session_event_order ON session_events(session_id, event_id);
CREATE INDEX activity_order ON session_events(session_id, event_id)
    WHERE kind NOT IN ('input_attached', 'session_state');
CREATE INDEX inbox ON session_events(session_id, event_id) WHERE kind = 'message_received';
CREATE INDEX turn_starts ON session_events(session_id, event_id) WHERE kind = 'turn_started';
CREATE INDEX event_parent ON session_events(parent_id) WHERE parent_id IS NOT NULL;
CREATE INDEX turn_events ON session_events(turn_id) WHERE turn_id IS NOT NULL;
CREATE UNIQUE INDEX tool_result ON session_events(tool_call_event_id) WHERE kind = 'tool_result';
CREATE UNIQUE INDEX terminal_event ON session_events(turn_id) WHERE kind = 'turn_finished';
CREATE UNIQUE INDEX one_attachment_per_input ON session_events(source_event_id) WHERE kind = 'input_attached';
CREATE UNIQUE INDEX turn_opening ON session_events(turn_id) WHERE kind = 'input_attached' AND parent_id = turn_id;

CREATE VIEW session_activity AS
SELECT * FROM session_events WHERE kind NOT IN ('input_attached', 'session_state');

CREATE VIEW pending_inputs AS
SELECT e.session_id, e.event_id, e.message_role, e.content
FROM session_events e WHERE e.kind = 'message_received' AND NOT EXISTS (
    SELECT 1 FROM session_events a WHERE a.kind = 'input_attached' AND a.source_event_id = e.event_id
);

CREATE VIEW open_turns AS
SELECT started.session_id, started.event_id AS turn_id
FROM session_events started WHERE started.kind = 'turn_started' AND NOT EXISTS (
    SELECT 1 FROM session_events finished
    WHERE finished.kind = 'turn_finished' AND finished.turn_id = started.event_id
);

CREATE VIEW turn_openings AS
SELECT t.session_id, t.event_id AS turn_id, m.event_id AS input_id, m.message_role AS role, m.content
FROM session_events a
JOIN session_events t ON t.event_id = a.turn_id
JOIN session_events m ON m.event_id = a.source_event_id
WHERE a.kind = 'input_attached' AND a.parent_id = a.turn_id
  AND t.kind = 'turn_started' AND m.kind = 'message_received';

-- The attachment supplies the position in the turn, the message keeps its identity.
CREATE VIEW turn_items AS
SELECT step.event_id AS position, step.session_id, step.turn_id, step.parent_id,
       e.event_id, e.kind, e.message_role, e.content
FROM session_events step JOIN session_events e ON e.event_id =
    CASE WHEN step.kind = 'input_attached' THEN step.source_event_id ELSE step.event_id END
WHERE step.turn_id IS NOT NULL;
