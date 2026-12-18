-- name: session_events :many
SELECT e.event_id, e.created_at, e.version, e.data, c.call_id
FROM session_event_index AS i JOIN events AS e ON e.event_id = i.event_id
LEFT JOIN tool_results AS r ON r.event_id = i.event_id
LEFT JOIN tool_calls AS c ON c.event_id = r.call_event_id
WHERE i.session_id = sqlc.arg(session) AND i.event_id > sqlc.arg(after_id)
ORDER BY i.event_id LIMIT sqlc.arg(page_size);
