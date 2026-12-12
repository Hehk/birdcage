-- name: insert_user_message :one
INSERT INTO chat_events (role, content, router_turn_kind, created_at)
VALUES ('user', sqlc.arg(message), 'turn_started', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING id;

-- name: recoverable_sources :many
SELECT id FROM chat_events WHERE role IN ('user', 'worker') AND routed = 0
UNION
SELECT source_chat_event_id FROM worker_session_events
WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL
  AND source_chat_event_id IS NOT NULL
ORDER BY 1;

-- name: source_inputs :many
SELECT session_id, event_id FROM worker_session_events
WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL
  AND source_chat_event_id = sqlc.arg(source)
ORDER BY event_id;

-- name: unrouted_content :many
SELECT role, content FROM chat_events
WHERE role IN ('user', 'worker') AND routed = 0 AND id = sqlc.arg(source);

-- name: recent_chat :many
WITH recent AS (
    SELECT * FROM chat_events WHERE id < sqlc.arg(before_id) AND role IN ('user', 'assistant')
    ORDER BY id DESC LIMIT 20
)
SELECT recent.role, substr(recent.content, 1, 2000) AS content, outcome.session_id
FROM recent
LEFT JOIN worker_session_events AS outcome ON outcome.event_id = recent.worker_outcome_event_id
ORDER BY recent.id;
