CREATE TEMP TABLE downgrade_guard (
    used INTEGER CONSTRAINT "Cannot revert: older binaries cannot replay ModelInputAccepted events" CHECK (used = 0)
) STRICT;

INSERT INTO downgrade_guard SELECT EXISTS (
    SELECT 1 FROM events WHERE json_extract(data, '$.kind') = 'ModelInputAccepted'
);

DROP TABLE downgrade_guard;
ALTER TABLE context_checkpoints DROP COLUMN keep_receipts;
ALTER TABLE context_checkpoints DROP COLUMN request_turn;
DROP TABLE model_inputs;
