-- name: insert_message :exec
INSERT INTO session_messages (event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id)
VALUES (sqlc.arg(event_id), sqlc.arg(session), sqlc.arg(kind), sqlc.narg(role), sqlc.narg(phase), sqlc.arg(content), sqlc.narg(turn), sqlc.narg(source));

-- name: opening_message :one
SELECT event_id, message_role, content FROM session_messages WHERE event_id = sqlc.arg(event_id) AND kind = 'message_received';

-- name: conversation_messages :many
SELECT event_id, kind, message_role, phase, content
FROM session_messages WHERE session_id = sqlc.arg(session) AND (kind <> 'user' OR event_id < sqlc.arg(opening));

-- name: read_dialogue :many
SELECT event_id, turn_id, kind, phase, content
FROM session_messages WHERE session_id = sqlc.arg(session) AND event_id >= sqlc.arg(from_id) AND kind <> 'user'
ORDER BY event_id LIMIT sqlc.arg(page_size);
