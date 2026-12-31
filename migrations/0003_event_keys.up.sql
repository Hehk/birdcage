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
