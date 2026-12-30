CREATE TABLE context_checkpoints (
    session_id TEXT PRIMARY KEY NOT NULL,
    through_id INTEGER NOT NULL,
    summary TEXT NOT NULL,
    turn_id INTEGER NOT NULL,
    rounds INTEGER NOT NULL CHECK (rounds >= 0),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id),
    FOREIGN KEY (session_id, through_id) REFERENCES session_messages(session_id, event_id)
) STRICT;

ALTER TABLE sessions ADD COLUMN accepted_turn_id INTEGER;
ALTER TABLE sessions ADD COLUMN accepted_through_id INTEGER;
ALTER TABLE sessions ADD COLUMN accepted_input_tokens INTEGER CHECK (accepted_input_tokens >= 0);
ALTER TABLE sessions ADD COLUMN accepted_reasoning_omitted INTEGER CHECK (
    accepted_reasoning_omitted IN (0, 1)
    AND (accepted_turn_id IS NULL) = (accepted_through_id IS NULL)
    AND (accepted_turn_id IS NULL) = (accepted_reasoning_omitted IS NULL)
    AND (accepted_turn_id IS NOT NULL OR accepted_input_tokens IS NULL)
);

CREATE INDEX compaction_receipts ON session_messages(session_id, event_id)
WHERE kind IN ('message_received', 'user');

CREATE INDEX closed_turns_by_session ON turns(session_id, end_id)
WHERE end_id IS NOT NULL;
