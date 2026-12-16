-- name: interrupted_turn :one
SELECT o.turn_id, o.input_id, o.role, o.content FROM turn_openings o
JOIN open_turns t ON t.turn_id = o.turn_id
WHERE o.session_id = sqlc.arg(session);

-- name: turn_events :many
-- An input may arrive before the tool result it follows. Replay by parent, not insertion time.
WITH RECURSIVE chain(id, depth) AS (
    SELECT o.input_id, 0 FROM turn_openings o WHERE o.turn_id = sqlc.arg(turn)
    UNION ALL
    SELECT e.event_id, c.depth + 1 FROM chain AS c
    CROSS JOIN turn_items AS e ON e.parent_id = c.id
    WHERE e.turn_id = sqlc.arg(turn)
)
SELECT e.event_id, e.kind, e.message_role, e.content, e.tool, e.call_id, e.arguments, e.tool_call_event_id
-- Drive lookups from the chain; scanning the whole log grows with unrelated sessions.
FROM chain AS c CROSS JOIN session_events AS e ON e.event_id = c.id
WHERE c.depth > 0
ORDER BY c.depth, e.event_id;

-- name: turn_tail :one
SELECT e.event_id FROM turn_items AS e JOIN open_turns t ON t.turn_id = e.turn_id
WHERE e.turn_id = sqlc.arg(turn)
  AND NOT EXISTS (SELECT 1 FROM session_events AS child WHERE child.parent_id = e.event_id)
ORDER BY e.event_id DESC LIMIT 1;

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
SELECT event_id FROM session_events WHERE turn_id = sqlc.arg(turn) AND kind = 'turn_finished';

-- name: finish_turn :one
INSERT INTO session_events (session_id, kind, turn_id, content, parent_id, source_event_id, created_at)
SELECT o.session_id, 'turn_finished', o.turn_id, sqlc.arg(answer), sqlc.arg(parent), o.input_id,
       strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM turn_openings o WHERE o.turn_id = sqlc.arg(turn)
RETURNING event_id;

-- name: prior_messages :many
SELECT event_id, kind, content FROM turn_items
WHERE session_id = sqlc.arg(session) AND turn_id < CAST(sqlc.arg(turn) AS INTEGER)
  AND kind IN ('assistant', 'message_received')
ORDER BY position;
