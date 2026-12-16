-- name: record_direct_message :one
-- A direct submission appears in chat but only the addressed worker receives it.
INSERT INTO session_events (session_id, kind, content, created_at)
VALUES ('router', 'user', sqlc.arg(content), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: router_log :many
SELECT event_id, kind, message_role, content FROM turn_items
WHERE session_id = 'router' AND turn_id = sqlc.arg(turn) AND parent_id != turn_id
ORDER BY position;

-- name: append_router_event :one
INSERT INTO session_events (session_id, kind, content, source_event_id, turn_id, parent_id, created_at)
SELECT o.session_id, sqlc.arg(kind), sqlc.arg(content), o.input_id, o.turn_id, sqlc.arg(parent),
       strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM turn_openings o JOIN open_turns t ON t.turn_id = o.turn_id
WHERE o.session_id = 'router' AND o.turn_id = sqlc.arg(turn)
RETURNING event_id;

-- name: finished_router_turn :one
SELECT event_id FROM session_events
WHERE session_id = 'router' AND turn_id = sqlc.arg(turn) AND kind = 'turn_finished';

-- name: router_source :one
SELECT input_id FROM turn_openings WHERE session_id = 'router' AND turn_id = sqlc.arg(turn);

-- name: recent_chat :many
WITH recent AS (
    SELECT event_id, kind, content FROM session_events
    WHERE session_id = 'router' AND event_id < sqlc.arg(before_id)
      AND (kind IN ('user', 'turn_finished') OR message_role = 'user')
    ORDER BY event_id DESC LIMIT 20
)
SELECT CAST(CASE kind WHEN 'turn_finished' THEN 'assistant' ELSE 'user' END AS TEXT) AS role,
       substr(content, 1, 2000) AS content
FROM recent ORDER BY event_id;
