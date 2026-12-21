CREATE TABLE context_checkpoints_next (
    session_id TEXT PRIMARY KEY NOT NULL,
    through_id INTEGER NOT NULL,
    summary TEXT NOT NULL,
    FOREIGN KEY (session_id, through_id) REFERENCES session_messages(session_id, event_id)
) STRICT;

INSERT INTO context_checkpoints_next SELECT * FROM context_checkpoints;
DROP TABLE context_checkpoints;
ALTER TABLE context_checkpoints_next RENAME TO context_checkpoints;

CREATE INDEX compaction_receipts ON session_messages(session_id, event_id)
WHERE kind IN ('message_received', 'user');

CREATE INDEX tool_results_by_call ON session_messages(turn_id, call_event_id, event_id)
WHERE kind = 'tool_result';
