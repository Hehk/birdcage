-- name: insert_user_message :one
INSERT INTO chat_events (role, content, router_turn_kind, created_at)
VALUES ('user', sqlc.arg(message), 'turn_started', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING id;

-- name: insert_direct_message :one
INSERT INTO chat_events (role, content, routed, created_at)
VALUES ('user', sqlc.arg(message), 1, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING id;

-- name: queue_summary :one
INSERT INTO chat_events (role, content, router_turn_kind, created_at)
VALUES ('worker', sqlc.arg(content), 'worker_summary', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING id;

-- name: router_log :many
SELECT router_turn_kind, content FROM chat_events
WHERE source_chat_event_id = sqlc.arg(source) AND role = 'model'
ORDER BY id;

-- name: append_router_event :exec
INSERT INTO chat_events (role, content, source_chat_event_id, router_turn_kind, created_at)
VALUES ('model', sqlc.arg(content), sqlc.arg(source), sqlc.arg(kind), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));

-- name: route_status :one
SELECT routed FROM chat_events WHERE id = sqlc.arg(source) AND role IN ('user', 'worker');

-- name: insert_router_reply :exec
INSERT INTO chat_events (role, content, source_chat_event_id, router_turn_kind, created_at)
VALUES ('assistant', sqlc.arg(reply), sqlc.arg(source), 'turn_finished', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));

-- name: mark_routed :exec
UPDATE chat_events SET routed = 1 WHERE id = sqlc.arg(source);

-- name: recoverable_sources :many
SELECT id FROM chat_events WHERE role IN ('user', 'worker') AND routed = 0
UNION
SELECT source_chat_event_id FROM worker_session_events
WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL
  AND source_chat_event_id IS NOT NULL
ORDER BY 1;

-- name: source_inputs :many
SELECT session_id FROM worker_session_events
WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL
  AND source_chat_event_id = sqlc.arg(source)
ORDER BY event_id;

-- name: next_route :one
SELECT id, role, content FROM chat_events
WHERE role IN ('user', 'worker') AND routed = 0 ORDER BY id LIMIT 1;

-- name: router_inbox :many
SELECT c.id, c.role, c.content FROM chat_events c
WHERE c.id > sqlc.arg(source) AND c.role IN ('user', 'worker') AND c.routed = 0
  AND NOT EXISTS (SELECT 1 FROM chat_events e WHERE e.source_chat_event_id = c.id AND e.role = 'model')
ORDER BY c.id LIMIT sqlc.arg(page_size);

-- name: attach_router_message :exec
UPDATE chat_events SET routed = 1, source_chat_event_id = sqlc.arg(source),
    router_turn_kind = CASE WHEN role = 'user' THEN 'message_received' ELSE router_turn_kind END
WHERE id = sqlc.arg(message_id);

-- name: recent_chat :many
WITH recent AS (
    SELECT id, role, content FROM chat_events
    WHERE id < sqlc.arg(before_id) AND role IN ('user', 'assistant')
    ORDER BY id DESC LIMIT 20
)
SELECT role, substr(content, 1, 2000) AS content FROM recent ORDER BY id;
