-- name: insert_input :one
INSERT INTO session_events (session_id, kind, message_role, content, source_event_id, created_at)
VALUES (sqlc.arg(session), 'message_received', sqlc.arg(role), sqlc.arg(content), sqlc.arg(source), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: pending_sessions :many
SELECT session_id FROM open_turns
UNION
SELECT session_id FROM pending_inputs;

-- name: claim_input :one
INSERT INTO session_events (session_id, kind, created_at)
SELECT e.session_id, 'turn_started', strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM pending_inputs AS e
WHERE e.event_id = sqlc.arg(input) AND e.session_id = sqlc.arg(session)
  AND NOT EXISTS (SELECT 1 FROM open_turns AS active WHERE active.session_id = e.session_id)
RETURNING event_id;

-- name: attach_input :one
INSERT INTO session_events (session_id, kind, source_event_id, parent_id, turn_id, created_at)
SELECT e.session_id, 'input_attached', e.event_id, sqlc.arg(parent), t.turn_id, strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM pending_inputs e JOIN open_turns t ON t.session_id = e.session_id
WHERE e.event_id = sqlc.arg(input) AND t.turn_id = sqlc.arg(turn)
RETURNING event_id;

-- name: pending_messages :many
SELECT event_id, message_role, content FROM pending_inputs WHERE session_id = sqlc.arg(session) ORDER BY event_id;
