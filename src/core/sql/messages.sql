-- name: insert_message :exec
INSERT INTO session_messages (event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id, call_id, call_event_id)
VALUES (sqlc.arg(event_id), sqlc.arg(session), sqlc.arg(kind), sqlc.narg(role), sqlc.narg(phase), sqlc.arg(content), sqlc.narg(turn), sqlc.narg(source), sqlc.narg(call_id), sqlc.narg(call_event_id));

-- name: history :many
SELECT event_id, kind, message_role, phase, content, call_id, call_event_id
FROM session_messages
WHERE session_id = sqlc.arg(session) AND event_id > sqlc.arg(after_id)
  AND event_id <= coalesce(CAST(sqlc.narg(through_id) AS INTEGER), 9223372036854775807)
ORDER BY event_id;

-- name: retained_receipts :many
SELECT event_id, kind, message_role, phase, content, call_id, call_event_id
FROM session_messages
WHERE session_id = sqlc.arg(session) AND event_id >= sqlc.arg(input_id) AND event_id <= sqlc.arg(through_id)
  AND kind IN ('message_received', 'user') AND (CAST(sqlc.arg(keep_receipts) AS INTEGER) = 1 OR kind = 'user')
ORDER BY event_id;

-- name: read_dialogue :many
SELECT event_id, turn_id, kind, phase, content
FROM public_session_messages WHERE session_id = sqlc.arg(session) AND event_id >= sqlc.arg(from_id) AND kind <> 'user'
ORDER BY event_id LIMIT sqlc.arg(page_size);
