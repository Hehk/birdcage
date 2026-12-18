-- rebuild
DROP VIEW public_session_messages;

CREATE TABLE session_event_index (
    event_id INTEGER PRIMARY KEY REFERENCES events(event_id),
    session_id TEXT NOT NULL REFERENCES sessions(id),
    UNIQUE (session_id, event_id)
) STRICT;

INSERT INTO session_event_index (event_id, session_id)
SELECT event_id, session_id FROM session_messages
UNION ALL
SELECT turn_id, session_id FROM turns;

CREATE TEMP TABLE saved_turns AS SELECT * FROM turns;
CREATE TEMP TABLE saved_messages AS
SELECT event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id
FROM session_messages WHERE kind IN ('message_received', 'user', 'assistant', 'turn_failed');
DROP TABLE session_messages;
DROP TABLE turns;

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

INSERT INTO turns (turn_id, session_id, input_id, tail_id, end_id, outcome)
SELECT turn_id, session_id, input_id, tail_id, end_id, outcome FROM saved_turns;

INSERT INTO session_messages (event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id)
SELECT event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id FROM saved_messages;

DROP TABLE saved_messages;
DROP TABLE saved_turns;
