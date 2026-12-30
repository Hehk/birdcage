-- rebuild
CREATE TABLE events_with_keys (
    event_id INTEGER PRIMARY KEY CHECK (event_id > 0),
    created_at TEXT NOT NULL,
    version INTEGER NOT NULL CHECK (version > 0),
    data TEXT NOT NULL CHECK (json_valid(data)),
    event_key TEXT NOT NULL UNIQUE DEFAULT (
        lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' ||
              substr(hex(randomblob(2)), 2) || '-' ||
              substr('89ab', 1 + (random() & 3), 1) || substr(hex(randomblob(2)), 2) || '-' ||
              hex(randomblob(6)))
    )
) STRICT;

INSERT INTO events_with_keys (event_id, created_at, version, data)
SELECT event_id, created_at, version, data FROM events;

-- Normalize valid legacy keys without rewriting payloads. UNIQUE rejects ambiguous owners.
WITH supplied AS (
    SELECT event_id, lower(json_extract(data, '$.payload.client_message_id')) AS event_key
    FROM events_with_keys
    WHERE json_extract(data, '$.kind') IN ('UserReceived', 'DirectSubmitted')
      AND json_type(data, '$.payload.client_message_id') = 'text'
), valid AS (
    SELECT event_id, event_key FROM supplied
    WHERE length(CAST(event_key AS BLOB)) = 36
      AND event_key GLOB '????????-????-????-????-????????????'
      AND (substr(event_key, 1, 8) || substr(event_key, 10, 4) || substr(event_key, 15, 4) ||
           substr(event_key, 20, 4) || substr(event_key, 25, 12)) NOT GLOB '*[^0-9a-f]*'
)
UPDATE events_with_keys
SET event_key = (SELECT event_key FROM valid WHERE valid.event_id = events_with_keys.event_id)
WHERE event_id IN (SELECT event_id FROM valid);

-- The UNIQUE event_key index replaces 0003's JSON lookup index, which drops with the old table.
DROP TABLE events;
ALTER TABLE events_with_keys RENAME TO events;

CREATE TRIGGER immutable_event_update BEFORE UPDATE ON events
BEGIN
    SELECT RAISE(ABORT, 'Events are immutable');
END;

CREATE TRIGGER immutable_event_delete BEFORE DELETE ON events
BEGIN
    SELECT RAISE(ABORT, 'Events are immutable');
END;
