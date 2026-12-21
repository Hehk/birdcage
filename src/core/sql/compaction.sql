-- name: context_checkpoint :one
SELECT c.through_id, c.summary, t.turn_id, t.input_id AS preserve_from
FROM context_checkpoints AS c
LEFT JOIN session_messages AS m ON m.event_id = c.through_id AND m.kind = 'tool_result'
LEFT JOIN turns AS t ON t.turn_id = m.turn_id
WHERE c.session_id = sqlc.arg(session);

-- name: save_context_checkpoint :exec
INSERT INTO context_checkpoints (session_id, through_id, summary)
VALUES (sqlc.arg(session), sqlc.arg(through_id), sqlc.arg(summary))
ON CONFLICT (session_id) DO UPDATE SET through_id = excluded.through_id, summary = excluded.summary;

-- name: clear_context_checkpoints :exec
DELETE FROM context_checkpoints;

-- name: latest_turn_end :one
SELECT end_id FROM turns
WHERE session_id = sqlc.arg(session) AND end_id IS NOT NULL
ORDER BY end_id DESC LIMIT 1;

-- name: require_turn_end :one
SELECT turn_id FROM turns WHERE session_id = sqlc.arg(session) AND end_id = sqlc.arg(through_id);

-- name: completed_tool_batch :one
SELECT boundary.event_id AS through_id
FROM session_messages AS boundary
WHERE boundary.session_id = sqlc.arg(session) AND boundary.kind = 'tool_result'
  AND boundary.event_id > sqlc.arg(after_id) AND boundary.event_id <= sqlc.arg(last_id)
  AND NOT EXISTS (
      SELECT 1 FROM session_messages AS call
      WHERE call.turn_id = boundary.turn_id AND call.kind = 'tool_call'
        AND call.event_id < boundary.event_id
        AND (SELECT count(*) FROM session_messages AS result
             WHERE result.turn_id = call.turn_id AND result.kind = 'tool_result'
               AND result.call_event_id = call.event_id AND result.event_id > call.event_id
               AND result.event_id <= boundary.event_id) <> 1
  )
  AND NOT EXISTS (
      SELECT 1 FROM session_messages AS result
      LEFT JOIN session_messages AS call ON call.event_id = result.call_event_id
          AND call.turn_id = result.turn_id AND call.kind = 'tool_call' AND call.event_id < result.event_id
      WHERE result.turn_id = boundary.turn_id AND result.kind = 'tool_result'
        AND result.event_id <= boundary.event_id AND call.event_id IS NULL
  )
ORDER BY boundary.event_id DESC LIMIT 1;

-- name: covered_tool_rounds :one
SELECT count(*) AS rounds FROM (
    SELECT sum(CASE kind WHEN 'tool_call' THEN 1 ELSE -1 END) OVER (ORDER BY event_id) AS pending
    FROM session_messages
    WHERE turn_id = sqlc.arg(turn) AND event_id <= sqlc.arg(through_id)
      AND kind IN ('tool_call', 'tool_result')
) WHERE pending = 0;
