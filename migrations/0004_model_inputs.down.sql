CREATE TEMP TABLE downgrade_guard (
    used INTEGER CONSTRAINT "Cannot revert: older binaries cannot replay accepted inputs or retained deliveries" CHECK (used = 0)
) STRICT;

INSERT INTO downgrade_guard SELECT EXISTS (
    SELECT 1 FROM events WHERE json_extract(data, '$.kind') = 'ModelInputAccepted'
) OR EXISTS (
    SELECT 1 FROM context_checkpoints WHERE request_turn IS NOT NULL
);

DROP TABLE downgrade_guard;
ALTER TABLE context_checkpoints DROP COLUMN keep_receipts;
ALTER TABLE context_checkpoints DROP COLUMN request_turn;
DROP TABLE model_inputs;
