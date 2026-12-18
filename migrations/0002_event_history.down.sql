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

INSERT INTO reasoning_items (event_id, session_id, turn_id, content)
SELECT event_id, data ->> '$.payload.session_id', data ->> '$.payload.turn_id', data ->> '$.payload.content'
FROM events WHERE data ->> '$.kind' = 'ReasoningReceived';

INSERT INTO tool_calls (event_id, session_id, turn_id, call_id, source)
SELECT event_id, data ->> '$.payload.session_id', data ->> '$.payload.turn_id',
       data ->> '$.payload.call_id', data ->> '$.payload.tool.Repl.source'
FROM events WHERE data ->> '$.kind' = 'ToolCalled';

INSERT INTO tool_results (event_id, call_event_id, output)
SELECT event_id, data ->> '$.payload.call_event_id', data ->> '$.payload.output'
FROM events WHERE data ->> '$.kind' = 'ToolReturned';
