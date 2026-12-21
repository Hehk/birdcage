CREATE TEMP TABLE upgrade_guard (
    pending INTEGER CONSTRAINT "Unresolved tool calls on open turns: finish prior work with the previous version or start with a fresh state directory" CHECK (pending = 0)
) STRICT;

INSERT INTO upgrade_guard SELECT EXISTS (
    SELECT 1 FROM turns
    JOIN session_messages AS call ON call.turn_id = turns.turn_id
    WHERE turns.end_id IS NULL AND call.kind = 'tool_call'
      AND NOT EXISTS (
          SELECT 1 FROM session_messages AS result
          WHERE result.turn_id = call.turn_id AND result.call_event_id = call.event_id
      )
);

DROP TABLE upgrade_guard;

CREATE TABLE repl_programs (
    call_event_id INTEGER PRIMARY KEY REFERENCES events(event_id),
    source TEXT NOT NULL,
    bundle BLOB NOT NULL CHECK (length(bundle) BETWEEN 8 AND 1048576)
) STRICT;

CREATE TABLE repl_replies (
    call_event_id INTEGER NOT NULL REFERENCES repl_programs(call_event_id),
    step INTEGER NOT NULL CHECK (step >= 0),
    ok INTEGER NOT NULL CHECK (ok IN (0, 1)),
    text TEXT NOT NULL,
    journal_bytes INTEGER NOT NULL CHECK (journal_bytes BETWEEN 1 AND 8388608),
    PRIMARY KEY (call_event_id, step)
) STRICT, WITHOUT ROWID;
