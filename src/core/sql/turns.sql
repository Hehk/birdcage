-- name: interrupted_turn :one
SELECT o.turn_id, o.input_id, o.role, o.content FROM turn_openings o
JOIN open_turns t ON t.turn_id = o.turn_id
WHERE o.session_id = sqlc.arg(session);

-- name: turn_events :many
-- The agent already has the opening input. Later messages belong at attachment time.
SELECT event_id, kind, message_role, content, tool, call_id, arguments, tool_call_event_id
FROM turn_items WHERE turn_id = sqlc.arg(turn) AND parent_id != turn_id
ORDER BY position;

-- name: turn_tail :one
SELECT e.event_id FROM turn_items AS e JOIN open_turns t ON t.turn_id = e.turn_id
WHERE e.turn_id = sqlc.arg(turn)
ORDER BY e.position DESC LIMIT 1;

-- name: append_text :exec
INSERT INTO session_events (session_id, kind, content, turn_id, parent_id, created_at)
VALUES (sqlc.arg(session), sqlc.arg(kind), sqlc.arg(content), sqlc.arg(turn), sqlc.arg(parent),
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
FROM turn_openings o WHERE o.turn_id = sqlc.arg(turn) AND o.session_id = sqlc.arg(session)
RETURNING event_id;

-- name: prior_messages :many
SELECT event_id, kind, content FROM turn_items
WHERE session_id = sqlc.arg(session) AND turn_id < CAST(sqlc.arg(turn) AS INTEGER)
  AND (kind IN ('assistant', 'message_received') OR (kind = 'turn_succeeded' AND content != ''))
ORDER BY position;
