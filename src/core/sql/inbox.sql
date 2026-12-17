-- name: insert_input :one
INSERT INTO session_events (session_id, kind, message_role, content, source_event_id, created_at)
VALUES (sqlc.arg(session), 'message_received', sqlc.arg(role), sqlc.arg(content), sqlc.arg(source), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: pending_sessions :many
SELECT session_id FROM pending_turns ORDER BY session_id;

-- name: pending_turn :one
SELECT input_id, message_role, content, turn_id FROM pending_turns WHERE session_id = sqlc.arg(session);

-- name: start_turn :one
INSERT INTO session_events (session_id, kind, source_event_id, created_at)
SELECT p.session_id, 'turn_started', p.input_id, strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM pending_turns p WHERE p.session_id = sqlc.arg(session) AND p.turn_id IS NULL
RETURNING event_id;
