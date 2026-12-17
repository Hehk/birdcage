-- name: conversation_events :many
SELECT event_id, kind, message_role, phase, content, tool, call_id, arguments, tool_call_event_id
FROM session_activity
WHERE session_id = sqlc.arg(session) AND kind != 'turn_started'
  -- Direct submissions are chat history, not new instructions to a running router.
  AND (kind != 'user' OR event_id < sqlc.arg(opening))
ORDER BY event_id;

-- name: turn_tail :one
SELECT CAST(coalesce((SELECT max(event_id) FROM session_events WHERE turn_id = t.turn_id), t.input_id) AS INTEGER) AS event_id
FROM turns t WHERE t.turn_id = sqlc.arg(turn) AND t.end_id IS NULL;

-- name: append_text :exec
INSERT INTO session_events (session_id, kind, content, phase, turn_id, parent_id, created_at)
VALUES (sqlc.arg(session), sqlc.arg(kind), sqlc.arg(content), sqlc.arg(phase), sqlc.arg(turn), sqlc.arg(parent),
        strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));

-- name: insert_call :one
INSERT INTO session_events (session_id, kind, tool, call_id, arguments, turn_id, parent_id, created_at)
VALUES (sqlc.arg(session), 'tool_call', sqlc.arg(tool), sqlc.arg(call_id), sqlc.arg(arguments),
        sqlc.arg(turn), sqlc.arg(parent), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: finish_call :one
INSERT INTO session_events (session_id, kind, tool, call_id, content, turn_id, parent_id, tool_call_event_id, created_at)
SELECT e.session_id, 'tool_result', e.tool, e.call_id, sqlc.arg(output), e.turn_id, sqlc.arg(parent), e.event_id,
       strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM session_events AS e
WHERE e.event_id = sqlc.arg(event) AND e.session_id = sqlc.arg(session) AND e.turn_id = sqlc.arg(turn)
  AND e.kind = 'tool_call' AND e.tool = sqlc.arg(tool) AND e.call_id = sqlc.arg(call_id)
RETURNING event_id;

-- name: finished_turn :one
SELECT event_id FROM session_events WHERE turn_id = sqlc.arg(turn) AND kind IN ('turn_succeeded', 'turn_failed');

-- name: finish_turn :one
INSERT INTO session_events (session_id, kind, turn_id, content, parent_id, source_event_id, created_at)
SELECT o.session_id, sqlc.arg(kind), o.turn_id, sqlc.arg(content), sqlc.arg(parent), o.input_id,
       strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM turns o WHERE o.turn_id = sqlc.arg(turn) AND o.session_id = sqlc.arg(session) AND o.end_id IS NULL
RETURNING event_id;
