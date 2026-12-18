-- name: append_event :one
INSERT INTO events (version, data, created_at)
VALUES (sqlc.arg(version), sqlc.arg(data), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id, created_at;

-- name: replay_page :many
SELECT event_id, created_at, version, data FROM events
WHERE event_id > sqlc.arg(after_id) ORDER BY event_id LIMIT 256;

-- name: history :many
SELECT e.event_id, e.version, e.data
FROM session_event_index AS i JOIN events AS e ON e.event_id = i.event_id
WHERE i.session_id = sqlc.arg(session) ORDER BY i.event_id;

-- name: index_event :exec
INSERT INTO session_event_index (event_id, session_id) VALUES (sqlc.arg(event_id), sqlc.arg(session));

-- name: clear_work :exec
UPDATE sessions SET pending_input_id = NULL, open_turn_id = NULL;

-- name: clear_messages :exec
DELETE FROM session_messages;

-- name: clear_turns :exec
DELETE FROM turns;

-- name: clear_event_index :exec
DELETE FROM session_event_index;

-- name: clear_sessions :exec
DELETE FROM sessions;
