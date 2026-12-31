-- name: append_event :one
INSERT INTO events (version, data, created_at)
VALUES (sqlc.arg(version), sqlc.arg(data), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id, created_at;

-- name: append_keyed_event :one
INSERT INTO events (event_key, version, data, created_at)
VALUES (sqlc.arg(event_key), sqlc.arg(version), sqlc.arg(data), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id, created_at;

-- name: replay_page :many
SELECT event_id, event_key, created_at, version, data FROM events
WHERE event_id > sqlc.arg(after_id) ORDER BY event_id LIMIT sqlc.arg(page_size);

-- name: event_by_key :one
SELECT event_id, version, data FROM events WHERE event_key = sqlc.arg(event_key);

-- name: clear_work :exec
UPDATE sessions SET pending_input_id = NULL, open_turn_id = NULL;

-- name: clear_messages :exec
DELETE FROM session_messages;

-- name: clear_turns :exec
DELETE FROM turns;

-- name: clear_sessions :exec
DELETE FROM sessions;
