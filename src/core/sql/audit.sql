-- name: router_events :many
SELECT id, role, router_turn_kind, content, source_chat_event_id, worker_outcome_event_id, created_at
FROM chat_events
WHERE id > sqlc.arg(after_id)
ORDER BY id LIMIT sqlc.arg(page_size);

-- name: worker_events :many
SELECT event_id AS id, kind, content, parent_id, turn_id, source_chat_event_id,
       tool_call_event_id, tool, call_id, arguments, created_at
FROM worker_session_events
WHERE session_id = sqlc.arg(session) AND event_id > sqlc.arg(after_id)
ORDER BY event_id LIMIT sqlc.arg(page_size);
