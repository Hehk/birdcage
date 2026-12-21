CREATE TEMP TABLE downgrade_guard (
    used INTEGER CONSTRAINT "Cannot revert: older binaries cannot replay ContextCompacted or ModelInputAccepted events" CHECK (used = 0)
) STRICT;

INSERT INTO downgrade_guard SELECT EXISTS (
    SELECT 1 FROM events WHERE json_extract(data, '$.kind') IN ('ContextCompacted', 'ModelInputAccepted')
);

DROP TABLE downgrade_guard;
DROP TABLE model_inputs;
DROP TABLE context_checkpoints;
DROP INDEX tool_results_by_call;
DROP INDEX compaction_receipts;
DROP INDEX turn_ends;
