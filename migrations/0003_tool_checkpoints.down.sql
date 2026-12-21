CREATE TEMP TABLE downgrade_guard (
    used INTEGER CONSTRAINT "Cannot revert: older binaries cannot replay tool-boundary checkpoints" CHECK (used = 0)
) STRICT;

INSERT INTO downgrade_guard SELECT EXISTS (
    SELECT 1 FROM events
    WHERE json_extract(data, '$.kind') = 'ContextCompacted'
      AND NOT EXISTS (
          SELECT 1 FROM turns
          WHERE session_id = json_extract(events.data, '$.payload.session_id')
            AND end_id = json_extract(events.data, '$.payload.through_id')
      )
);

DROP TABLE downgrade_guard;

CREATE TABLE context_checkpoints_previous (
    session_id TEXT PRIMARY KEY NOT NULL,
    through_id INTEGER NOT NULL,
    summary TEXT NOT NULL,
    FOREIGN KEY (session_id, through_id) REFERENCES turns(session_id, end_id)
) STRICT;

INSERT INTO context_checkpoints_previous SELECT * FROM context_checkpoints;
DROP TABLE context_checkpoints;
ALTER TABLE context_checkpoints_previous RENAME TO context_checkpoints;
DROP INDEX compaction_receipts;
DROP INDEX tool_results_by_call;
