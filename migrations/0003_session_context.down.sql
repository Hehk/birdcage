CREATE TEMP TABLE downgrade_guard (
    used INTEGER CONSTRAINT "Cannot revert: history contains compaction state" CHECK (used = 0)
) STRICT;

INSERT INTO downgrade_guard SELECT EXISTS (
    SELECT 1 FROM events
    WHERE json_extract(data, '$.kind') = 'ContextCompacted'
       OR json_type(data, '$.payload.accepted') IS NOT NULL
);

DROP TABLE downgrade_guard;
ALTER TABLE sessions DROP COLUMN accepted_reasoning_omitted;
ALTER TABLE sessions DROP COLUMN accepted_input_tokens;
ALTER TABLE sessions DROP COLUMN accepted_through_id;
ALTER TABLE sessions DROP COLUMN accepted_turn_id;
DROP TABLE context_checkpoints;
DROP INDEX compaction_receipts;
DROP INDEX closed_turns_by_session;
