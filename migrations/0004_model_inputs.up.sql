CREATE TABLE model_inputs (
    session_id TEXT PRIMARY KEY NOT NULL,
    turn_id INTEGER NOT NULL,
    through_id INTEGER NOT NULL,
    input_tokens INTEGER CHECK (input_tokens >= 0),
    FOREIGN KEY (session_id, turn_id) REFERENCES turns(session_id, turn_id),
    FOREIGN KEY (session_id, through_id) REFERENCES session_messages(session_id, event_id)
) STRICT;

ALTER TABLE context_checkpoints ADD COLUMN request_turn INTEGER REFERENCES turns(turn_id);
ALTER TABLE context_checkpoints ADD COLUMN keep_receipts INTEGER NOT NULL DEFAULT 1;
