-- rebuild
CREATE TEMP TABLE saved_turns AS SELECT * FROM turns;
CREATE TEMP TABLE saved_messages AS SELECT * FROM session_messages;
DROP TABLE session_messages;
DROP TABLE turns;

CREATE TABLE turns (
    turn_id INTEGER PRIMARY KEY CHECK (turn_id > 0),
    session_id TEXT NOT NULL REFERENCES sessions(id),
    input_id INTEGER NOT NULL UNIQUE,
    tail_id INTEGER NOT NULL,
    end_id INTEGER UNIQUE CHECK (end_id = tail_id),
    outcome TEXT CHECK (outcome IN ('succeeded', 'failed')),
    CHECK ((end_id IS NULL) = (outcome IS NULL)),
    UNIQUE (session_id, turn_id),
    FOREIGN KEY (session_id, input_id) REFERENCES session_messages(session_id, event_id) DEFERRABLE INITIALLY DEFERRED,
    FOREIGN KEY (session_id, tail_id) REFERENCES session_messages(session_id, event_id) DEFERRABLE INITIALLY DEFERRED
) STRICT;

CREATE UNIQUE INDEX one_open_turn ON turns(session_id) WHERE end_id IS NULL;

CREATE TABLE session_messages (
    event_id INTEGER PRIMARY KEY CHECK (event_id > 0),
    session_id TEXT NOT NULL REFERENCES sessions(id),
    kind TEXT NOT NULL CHECK (kind IN (
        'message_received', 'user', 'assistant', 'turn_failed', 'reasoning', 'tool_call', 'tool_result', 'turn_succeeded'
    )),
    message_role TEXT CHECK (message_role IN ('user', 'worker')),
    phase TEXT CHECK (phase IS NULL OR (kind = 'assistant' AND phase IN ('commentary', 'final_answer'))),
    content TEXT NOT NULL,
    turn_id INTEGER,
    source_event_id INTEGER REFERENCES session_messages(event_id),
    call_id TEXT,
    call_event_id INTEGER,
    CHECK ((kind = 'message_received') = (message_role IS NOT NULL)),
    CHECK (kind = 'message_received' OR source_event_id IS NULL),
    CHECK ((kind IN ('assistant', 'turn_failed', 'reasoning', 'tool_call', 'tool_result', 'turn_succeeded')) = (turn_id IS NOT NULL)),
    CHECK ((kind = 'tool_call') = (call_id IS NOT NULL)),
    CHECK ((kind = 'tool_result') = (call_event_id IS NOT NULL)),
    CHECK (kind <> 'turn_succeeded' OR content = ''),
    UNIQUE (session_id, event_id),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id),
    FOREIGN KEY (session_id, call_event_id) REFERENCES session_messages(session_id, event_id)
) STRICT;

CREATE INDEX message_sources ON session_messages(source_event_id) WHERE source_event_id IS NOT NULL;
CREATE INDEX turn_messages ON session_messages(turn_id, event_id) WHERE turn_id IS NOT NULL;

INSERT INTO turns (turn_id, session_id, input_id, tail_id, end_id, outcome)
SELECT turn_id, session_id, input_id, tail_id, end_id, outcome FROM saved_turns;

INSERT INTO session_messages (event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id)
SELECT event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id FROM saved_messages;

WITH history_kinds(event_kind, message_kind) AS (
    VALUES ('ReasoningReceived', 'reasoning'), ('ToolCalled', 'tool_call'),
           ('ToolReturned', 'tool_result'), ('TurnSucceeded', 'turn_succeeded')
)
INSERT INTO session_messages (event_id, session_id, kind, content, turn_id, call_id, call_event_id)
SELECT e.event_id, i.session_id, k.message_kind,
       CASE k.message_kind
           WHEN 'reasoning' THEN e.data ->> '$.payload.content'
           WHEN 'tool_call' THEN e.data ->> '$.payload.tool.Repl.source'
           WHEN 'tool_result' THEN e.data ->> '$.payload.output'
           WHEN 'turn_succeeded' THEN ''
       END,
       e.data ->> '$.payload.turn_id',
       CASE WHEN k.message_kind = 'tool_call' THEN e.data ->> '$.payload.call_id' END,
       CASE WHEN k.message_kind = 'tool_result' THEN e.data ->> '$.payload.call_event_id' END
FROM session_event_index AS i
JOIN events AS e ON e.event_id = i.event_id
JOIN history_kinds AS k ON k.event_kind = e.data ->> '$.kind'
WHERE e.version = 1;

DROP TABLE saved_messages;
DROP TABLE saved_turns;
DROP TABLE session_event_index;

CREATE VIEW public_session_messages AS
SELECT event_id, session_id, turn_id, kind, phase, content FROM session_messages
WHERE kind IN ('message_received', 'user', 'assistant', 'turn_failed');
