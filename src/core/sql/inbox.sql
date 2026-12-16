-- name: insert_input :one
INSERT INTO worker_session_events (session_id, kind, content, source_chat_event_id, created_at)
VALUES (sqlc.arg(session), 'message_received', sqlc.arg(content), sqlc.arg(source), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: pending_sessions :many
SELECT session_id FROM open_worker_turns
UNION
SELECT session_id FROM worker_session_events WHERE kind = 'message_received' AND parent_id IS NULL
UNION
SELECT CAST(sqlc.arg(router) AS TEXT) AS session_id
WHERE EXISTS (SELECT 1 FROM chat_events WHERE role IN ('user', 'worker') AND routed = 0);

-- name: claim_input :one
INSERT INTO worker_session_events (session_id, kind, created_at)
SELECT e.session_id, 'turn_started', strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM worker_session_events AS e
WHERE e.event_id = sqlc.arg(input) AND e.session_id = sqlc.arg(session)
  AND e.kind = 'message_received' AND e.parent_id IS NULL AND e.turn_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM open_worker_turns AS active WHERE active.session_id = e.session_id)
RETURNING event_id;

-- name: attach_input :one
UPDATE worker_session_events SET parent_id = sqlc.arg(parent), turn_id = sqlc.arg(turn)
WHERE event_id = sqlc.arg(input) AND kind = 'message_received' AND parent_id IS NULL
RETURNING content;

-- name: pending_messages :many
SELECT event_id, content FROM worker_session_events
WHERE session_id = sqlc.arg(session) AND kind = 'message_received' AND parent_id IS NULL
ORDER BY event_id;
