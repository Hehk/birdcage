-- name: interrupted_turns :many
SELECT session_id, turn_id FROM open_worker_turns ORDER BY turn_id;

-- name: opening_for_turn :one
SELECT content FROM worker_session_events
WHERE session_id = sqlc.arg(session) AND kind = 'message_received'
  AND turn_id = sqlc.arg(turn) AND parent_id = sqlc.arg(turn)
ORDER BY event_id LIMIT 1;

-- name: turn_events :many
-- An input may arrive before the tool result it follows. Replay by parent, not insertion time.
WITH RECURSIVE chain(id, depth) AS (
    SELECT event_id, 0 FROM worker_session_events WHERE event_id = sqlc.arg(turn)
    UNION ALL
    SELECT e.event_id, c.depth + 1 FROM chain AS c
    JOIN worker_session_events AS e ON e.parent_id = c.id
    WHERE e.turn_id = sqlc.arg(turn)
)
SELECT e.event_id, e.kind, e.content, e.tool, e.call_id, e.arguments, e.tool_call_event_id
FROM chain AS c JOIN worker_session_events AS e ON e.event_id = c.id
-- Repeating the turn filter here avoids a scan of every session during replay.
WHERE c.depth > 0 AND e.turn_id = sqlc.arg(turn)
ORDER BY c.depth, e.event_id;

-- name: turn_tail :one
SELECT e.event_id FROM worker_session_events AS e
WHERE e.turn_id = sqlc.arg(turn) AND e.parent_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM worker_session_events AS child WHERE child.parent_id = e.event_id)
ORDER BY e.event_id DESC LIMIT 1;

-- name: append_text :exec
INSERT INTO worker_session_events (session_id, kind, content, turn_id, parent_id, created_at)
VALUES (sqlc.arg(session), sqlc.arg(kind), sqlc.arg(content), sqlc.arg(turn), sqlc.arg(parent),
        strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));

-- name: insert_call :one
INSERT INTO worker_session_events (session_id, kind, tool, call_id, arguments, turn_id, parent_id, created_at)
VALUES (sqlc.arg(session), 'tool_call', sqlc.arg(tool), sqlc.arg(call_id), sqlc.arg(arguments),
        sqlc.arg(turn), sqlc.arg(parent), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
RETURNING event_id;

-- name: finish_call :one
INSERT INTO worker_session_events (session_id, kind, tool, call_id, content, turn_id, parent_id, tool_call_event_id, created_at)
SELECT e.session_id, 'tool_result', e.tool, e.call_id, sqlc.arg(output), e.turn_id, sqlc.arg(parent), e.event_id,
       strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM worker_session_events AS e
WHERE e.event_id = sqlc.arg(event) AND e.session_id = sqlc.arg(session) AND e.turn_id = sqlc.arg(turn)
  AND e.kind = 'tool_call' AND e.tool = sqlc.arg(tool) AND e.call_id = sqlc.arg(call_id)
RETURNING event_id;

-- name: finish_turn :one
INSERT INTO worker_session_events (session_id, kind, turn_id, content, parent_id, created_at)
SELECT e.session_id, 'turn_finished', e.event_id, sqlc.arg(answer), sqlc.arg(parent), strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM worker_session_events AS e WHERE e.event_id = sqlc.arg(turn) AND e.kind = 'turn_started'
RETURNING event_id;

-- name: prior_messages :many
SELECT event_id, kind, content FROM worker_session_events
WHERE session_id = sqlc.arg(session) AND event_id < sqlc.arg(turn) AND turn_id IS NOT sqlc.arg(turn)
  AND (kind = 'assistant' OR (kind = 'message_received' AND parent_id IS NOT NULL AND turn_id IS NOT NULL))
ORDER BY CASE WHEN kind = 'message_received' THEN max(event_id, turn_id) ELSE event_id END, event_id;
