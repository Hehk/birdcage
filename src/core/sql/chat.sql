-- name: record_direct_message :one
-- A direct submission appears in chat but only the addressed worker receives it.
INSERT INTO session_events (session_id, kind, content, created_at)
VALUES ('router', 'user', sqlc.arg(content), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: router_source :one
SELECT CAST(input_id AS INTEGER) AS input_id FROM turns WHERE session_id = 'router' AND turn_id = sqlc.arg(turn);

-- name: recent_chat :many
WITH recent AS (
    SELECT event_id, kind, content FROM session_events
    WHERE session_id = 'router' AND event_id < sqlc.arg(before_id)
      AND (kind IN ('user', 'turn_succeeded', 'turn_failed') OR message_role = 'user')
    ORDER BY event_id DESC LIMIT 20
)
SELECT CAST(CASE kind WHEN 'turn_succeeded' THEN 'assistant' WHEN 'turn_failed' THEN 'error' ELSE 'user' END AS TEXT) AS role,
       substr(content, 1, 2000) AS content
FROM recent ORDER BY event_id;
