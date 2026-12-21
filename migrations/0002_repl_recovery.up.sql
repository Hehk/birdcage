CREATE TABLE repl_pins (
    call_event_id INTEGER PRIMARY KEY REFERENCES events(event_id),
    bundle BLOB CHECK (length(bundle) BETWEEN 8 AND 1048576)
) STRICT;

CREATE TABLE repl_replies (
    call_event_id INTEGER NOT NULL REFERENCES repl_pins(call_event_id),
    step INTEGER NOT NULL CHECK (step >= 0),
    ok INTEGER NOT NULL CHECK (ok IN (0, 1)),
    text TEXT NOT NULL,
    journal_bytes INTEGER NOT NULL CHECK (journal_bytes BETWEEN 1 AND 8388608),
    PRIMARY KEY (call_event_id, step)
) STRICT, WITHOUT ROWID;

-- Only these calls may have a filesystem journal from version 1.
INSERT INTO repl_pins (call_event_id)
SELECT call.event_id
FROM session_messages AS call
JOIN events ON events.event_id = call.event_id
JOIN turns ON turns.turn_id = call.turn_id
WHERE events.version = 1 AND call.kind = 'tool_call' AND turns.end_id IS NULL
    AND NOT EXISTS (
        SELECT 1 FROM session_messages AS result
        WHERE result.turn_id = call.turn_id AND result.call_event_id = call.event_id
    );
