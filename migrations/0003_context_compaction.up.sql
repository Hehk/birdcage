CREATE TABLE context_checkpoints (
    session_id TEXT PRIMARY KEY NOT NULL,
    through_id INTEGER NOT NULL,
    summary TEXT NOT NULL,
    turn_id INTEGER NOT NULL,
    keep_receipts INTEGER NOT NULL DEFAULT 1,
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id),
    FOREIGN KEY (session_id, through_id) REFERENCES session_messages(session_id, event_id)
) STRICT;

CREATE TABLE model_inputs (
    session_id TEXT PRIMARY KEY NOT NULL,
    turn_id INTEGER NOT NULL,
    through_id INTEGER NOT NULL,
    input_tokens INTEGER CHECK (input_tokens >= 0),
    reasoning_omitted INTEGER NOT NULL CHECK (reasoning_omitted IN (0, 1)),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id),
    FOREIGN KEY (session_id, through_id) REFERENCES session_messages(session_id, event_id)
) STRICT;

CREATE INDEX compaction_receipts ON session_messages(session_id, event_id)
WHERE kind IN ('message_received', 'user');

CREATE INDEX tool_results_by_call ON session_messages(turn_id, call_event_id, event_id)
WHERE kind = 'tool_result';
