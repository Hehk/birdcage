-- name: context_checkpoint :one
SELECT c.through_id, c.summary, t.turn_id, t.input_id AS preserve_from, c.keep_receipts, c.request_turn
FROM context_checkpoints AS c
LEFT JOIN session_messages AS m ON m.event_id = c.through_id AND m.kind = 'tool_result'
LEFT JOIN turns AS t ON t.turn_id = coalesce(c.request_turn, m.turn_id)
WHERE c.session_id = sqlc.arg(session);

-- name: save_context_checkpoint :exec
INSERT INTO context_checkpoints (session_id, through_id, summary, request_turn, keep_receipts)
VALUES (sqlc.arg(session), sqlc.arg(through_id), sqlc.arg(summary), sqlc.narg(request_turn), sqlc.arg(keep_receipts))
ON CONFLICT (session_id) DO UPDATE SET through_id = excluded.through_id, summary = excluded.summary,
    request_turn = excluded.request_turn, keep_receipts = excluded.keep_receipts;

-- name: clear_context_checkpoints :exec
DELETE FROM context_checkpoints;

-- name: model_input :one
SELECT i.turn_id, t.input_id, t.end_id, i.through_id, i.input_tokens,
    CAST(EXISTS (
        SELECT 1 FROM session_messages AS m
        WHERE m.turn_id = i.turn_id AND m.kind = 'tool_result' AND m.event_id <= i.through_id
    ) AS INTEGER) AS saw_tool_results
FROM model_inputs AS i JOIN turns AS t ON t.turn_id = i.turn_id
WHERE i.session_id = sqlc.arg(session);

-- name: last_visible_input :one
SELECT event_id FROM session_messages
WHERE session_id = sqlc.arg(session) AND kind <> 'user'
ORDER BY event_id DESC LIMIT 1;

-- name: save_model_input :exec
INSERT INTO model_inputs (session_id, turn_id, through_id, input_tokens)
VALUES (sqlc.arg(session), sqlc.arg(turn), sqlc.arg(through_id), sqlc.narg(input_tokens))
ON CONFLICT (session_id) DO UPDATE SET turn_id = excluded.turn_id,
    through_id = excluded.through_id, input_tokens = excluded.input_tokens;

-- name: forget_model_input :exec
DELETE FROM model_inputs WHERE session_id = sqlc.arg(session);

-- name: clear_model_inputs :exec
DELETE FROM model_inputs;

-- name: earlier_turn_cut :one
SELECT t.turn_id, t.input_id, CAST(t.end_id AS INTEGER) AS through_id
FROM turns AS t
WHERE t.session_id = sqlc.arg(session) AND t.end_id > CAST(sqlc.arg(after_id) AS INTEGER)
  AND t.end_id <= CAST(sqlc.arg(fit_through) AS INTEGER)
  AND t.turn_id < (
    SELECT latest.turn_id FROM turns AS latest WHERE latest.session_id = sqlc.arg(session) AND latest.end_id IS NOT NULL
    ORDER BY latest.turn_id DESC LIMIT 1
  )
ORDER BY t.turn_id DESC LIMIT 1;

-- name: only_closed_opening :one
SELECT t.turn_id, t.input_id FROM turns AS t
WHERE t.session_id = sqlc.arg(session) AND t.end_id IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM turns AS other WHERE other.session_id = sqlc.arg(session) AND other.end_id IS NOT NULL LIMIT 1 OFFSET 1
  )
LIMIT 1;

-- name: legacy_fit_opening :one
SELECT t.input_id FROM turns AS t
JOIN sessions AS s ON s.id = t.session_id AND s.open_turn_id IS NOT NULL
WHERE t.session_id = sqlc.arg(session) AND (t.outcome = 'succeeded' OR EXISTS (
    SELECT 1 FROM session_messages AS m
    WHERE m.turn_id = t.turn_id AND m.kind IN ('assistant', 'reasoning', 'tool_call')
))
ORDER BY t.turn_id DESC LIMIT 1;

-- name: require_turn_end :one
SELECT turn_id FROM turns WHERE session_id = sqlc.arg(session) AND end_id = CAST(sqlc.arg(through_id) AS INTEGER);

-- name: completed_tool_batch :one
SELECT boundary.event_id AS through_id
FROM session_messages AS boundary
WHERE boundary.session_id = sqlc.arg(session) AND boundary.kind = 'tool_result'
  AND boundary.event_id = sqlc.arg(through_id)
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
  );

-- name: covered_tool_rounds :one
SELECT count(*) AS rounds FROM (
    SELECT sum(CASE kind WHEN 'tool_call' THEN 1 ELSE -1 END) OVER (ORDER BY event_id) AS pending
    FROM session_messages
    WHERE turn_id = sqlc.arg(turn) AND event_id <= sqlc.arg(through_id)
      AND kind IN ('tool_call', 'tool_result')
) WHERE pending = 0;
