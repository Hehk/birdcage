-- name: record_direct_message :one
-- A direct submission appears in chat but only the addressed worker receives it.
INSERT INTO session_events (session_id, kind, content, created_at)
VALUES ('router', 'user', sqlc.arg(content), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: router_source :one
SELECT CAST(input_id AS INTEGER) AS input_id FROM turns WHERE session_id = 'router' AND turn_id = sqlc.arg(turn);
