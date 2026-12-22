-- name: append_event :one
INSERT INTO events (version, data, created_at)
VALUES (sqlc.arg(version), sqlc.arg(data), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id, created_at;

-- name: replay_page :many
SELECT event_id, created_at, version, data FROM events
WHERE event_id > sqlc.arg(after_id) ORDER BY event_id LIMIT sqlc.arg(page_size);

-- name: find_submission :one
SELECT event_id, version, data FROM events
WHERE json_extract(data, '$.kind') IN ('UserReceived', 'DirectSubmitted')
  AND json_extract(data, '$.payload.client_message_id') = sqlc.arg(client_message_id);

-- name: clear_work :exec
UPDATE sessions SET pending_input_id = NULL, open_turn_id = NULL;

-- name: clear_messages :exec
DELETE FROM session_messages;

-- name: clear_turns :exec
DELETE FROM turns;

-- name: clear_sessions :exec
DELETE FROM sessions;
