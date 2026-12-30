-- name: insert_message :exec
INSERT INTO session_messages (event_id, session_id, kind, message_role, phase, content, turn_id, source_event_id, call_id, call_event_id)
VALUES (sqlc.arg(event_id), sqlc.arg(session), sqlc.arg(kind), sqlc.narg(role), sqlc.narg(phase), sqlc.arg(content), sqlc.narg(turn), sqlc.narg(source), sqlc.narg(call_id), sqlc.narg(call_event_id));

-- name: history :many
SELECT m.event_id, m.kind, m.message_role, m.phase, m.content, m.call_id, m.call_event_id
FROM session_messages AS m
WHERE m.session_id = sqlc.arg(session) AND m.event_id > CAST(sqlc.arg(after_id) AS INTEGER)
  AND m.event_id <= COALESCE(CAST(sqlc.narg(through_id) AS INTEGER), (
      SELECT max(event_id) FROM session_messages WHERE session_id = sqlc.arg(session)
  ))
UNION ALL
SELECT r.event_id, r.kind, r.message_role, r.phase, r.content, r.call_id, r.call_event_id
FROM session_messages AS r
WHERE r.session_id = sqlc.arg(session) AND r.event_id >= CAST(sqlc.arg(from_id) AS INTEGER)
  AND r.event_id <= CAST(sqlc.arg(after_id) AS INTEGER) AND r.kind IN ('message_received', 'user')
ORDER BY event_id;

-- name: read_dialogue :many
SELECT event_id, turn_id, kind, phase, content
FROM public_session_messages WHERE session_id = sqlc.arg(session) AND event_id >= sqlc.arg(from_id) AND kind <> 'user'
ORDER BY event_id LIMIT sqlc.arg(page_size);
