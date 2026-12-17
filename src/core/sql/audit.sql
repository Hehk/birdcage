-- name: session_events :many
SELECT e.event_id AS id, e.kind, e.message_role, e.phase, e.content,
       e.parent_id, e.turn_id, e.source_event_id,
       e.tool_call_event_id, e.tool, e.call_id, e.arguments, e.created_at
FROM session_activity e
WHERE e.session_id = sqlc.arg(session) AND e.event_id > sqlc.arg(after_id)
ORDER BY e.event_id LIMIT sqlc.arg(page_size);
