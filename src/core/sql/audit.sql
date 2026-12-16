-- name: session_events :many
SELECT e.event_id AS id, e.kind, e.message_role, e.content,
       coalesce(a.parent_id, e.parent_id) AS parent_id, coalesce(a.turn_id, e.turn_id) AS turn_id,
       e.source_event_id,
       e.tool_call_event_id, e.tool, e.call_id, e.arguments, e.created_at
FROM session_activity e
LEFT JOIN session_events a ON a.kind = 'input_attached' AND a.source_event_id = e.event_id
WHERE e.session_id = sqlc.arg(session) AND e.event_id > sqlc.arg(after_id)
ORDER BY e.event_id LIMIT sqlc.arg(page_size);
