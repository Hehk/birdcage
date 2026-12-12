-- name: router_events :many
SELECT CAST(id AS TEXT) AS id,
       CAST(CASE
           WHEN router_turn_kind IS NOT NULL THEN router_turn_kind
           WHEN worker_outcome_event_id IS NOT NULL THEN 'worker_update'
           WHEN source_chat_event_id IS NOT NULL THEN 'router_reply'
           ELSE role
       END AS TEXT) AS kind,
       content,
       '' AS parent_id,
       CAST(CASE router_turn_kind
           WHEN 'turn_started' THEN id
           WHEN 'turn_finished' THEN source_chat_event_id
           ELSE ''
       END AS TEXT) AS turn_id,
       CAST(coalesce(source_chat_event_id, '') AS TEXT) AS source_chat_event_id,
       CAST(coalesce(worker_outcome_event_id, '') AS TEXT) AS worker_outcome_event_id,
       '' AS tool_call_event_id,
       '' AS tool,
       '' AS call_id,
       '' AS arguments,
       created_at
FROM chat_events
WHERE id > sqlc.arg(after_id)
ORDER BY chat_events.id LIMIT sqlc.arg(page_size);

-- name: worker_events :many
SELECT CAST(event_id AS TEXT) AS id,
       kind,
       coalesce(content, '') AS content,
       CAST(coalesce(parent_id, '') AS TEXT) AS parent_id,
       CAST(coalesce(turn_id, '') AS TEXT) AS turn_id,
       CAST(coalesce(source_chat_event_id, '') AS TEXT) AS source_chat_event_id,
       '' AS worker_outcome_event_id,
       CAST(coalesce(tool_call_event_id, '') AS TEXT) AS tool_call_event_id,
       coalesce(tool, '') AS tool,
       coalesce(call_id, '') AS call_id,
       coalesce(arguments, '') AS arguments,
       created_at
FROM worker_session_events
WHERE session_id = sqlc.arg(session) AND event_id > sqlc.arg(after_id)
ORDER BY event_id LIMIT sqlc.arg(page_size);
