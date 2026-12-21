CREATE TEMP TABLE downgrade_guard (
    used INTEGER CONSTRAINT "Cannot revert: older binaries cannot replay ContextCompacted events" CHECK (used = 0)
) STRICT;

INSERT INTO downgrade_guard SELECT EXISTS (
    SELECT 1 FROM events WHERE json_extract(data, '$.kind') = 'ContextCompacted'
);

DROP TABLE downgrade_guard;
DROP TABLE context_checkpoints;
DROP INDEX turn_ends;
