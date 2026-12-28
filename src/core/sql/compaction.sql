-- name: context_checkpoint :one
SELECT c.through_id, c.summary, c.turn_id, t.input_id AS preserve_from, c.keep_receipts
FROM context_checkpoints AS c JOIN turns AS t ON t.session_id = c.session_id AND t.turn_id = c.turn_id
WHERE c.session_id = sqlc.arg(session);

-- name: save_context_checkpoint :one
INSERT INTO context_checkpoints (session_id, through_id, summary, turn_id, keep_receipts)
SELECT i.session_id, CAST(sqlc.arg(through_id) AS INTEGER), CAST(sqlc.arg(summary) AS TEXT),
    CAST(sqlc.arg(turn) AS INTEGER), CAST(sqlc.arg(keep_receipts) AS INTEGER)
FROM model_inputs AS i
WHERE i.session_id = sqlc.arg(session) AND i.through_id >= CAST(sqlc.arg(through_id) AS INTEGER)
ON CONFLICT (session_id) DO UPDATE SET through_id = excluded.through_id, summary = excluded.summary,
    turn_id = excluded.turn_id, keep_receipts = excluded.keep_receipts
WHERE excluded.through_id > context_checkpoints.through_id
RETURNING through_id;

-- name: clear_context_checkpoints :exec
DELETE FROM context_checkpoints;

-- name: model_input :one
SELECT i.turn_id, t.input_id, t.end_id, i.through_id, i.input_tokens, i.reasoning_omitted,
    CAST(EXISTS (
        SELECT 1 FROM session_messages AS m
        WHERE m.turn_id = i.turn_id AND m.kind = 'tool_result' AND m.event_id <= i.through_id
    ) AS INTEGER) AS saw_tool_results
FROM model_inputs AS i JOIN turns AS t ON t.turn_id = i.turn_id
WHERE i.session_id = sqlc.arg(session);

-- name: last_non_direct_message :one
SELECT event_id FROM session_messages
WHERE session_id = sqlc.arg(session) AND kind <> 'user'
ORDER BY event_id DESC LIMIT 1;

-- name: save_model_input :exec
INSERT INTO model_inputs (session_id, turn_id, through_id, input_tokens, reasoning_omitted)
VALUES (sqlc.arg(session), sqlc.arg(turn), sqlc.arg(through_id), sqlc.narg(input_tokens), sqlc.arg(reasoning_omitted))
ON CONFLICT (session_id) DO UPDATE SET turn_id = excluded.turn_id,
    through_id = excluded.through_id, input_tokens = excluded.input_tokens, reasoning_omitted = excluded.reasoning_omitted;

-- name: forget_model_input :exec
DELETE FROM model_inputs WHERE session_id = sqlc.arg(session);

-- name: clear_model_inputs :exec
DELETE FROM model_inputs;

-- name: live_turn :one
SELECT t.input_id, t.tail_id, t.end_id
FROM turns AS t JOIN sessions AS s ON s.id = t.session_id
WHERE t.session_id = sqlc.arg(session) AND t.turn_id = sqlc.arg(turn) AND s.deleted_at IS NULL;

-- name: closed_turns :many
SELECT t.turn_id, t.input_id, CAST(t.end_id AS INTEGER) AS end_id
FROM turns AS t
WHERE t.session_id = sqlc.arg(session) AND t.end_id IS NOT NULL
  AND t.end_id > CAST(sqlc.arg(after_id) AS INTEGER)
  AND t.end_id <= CAST(sqlc.arg(through_id) AS INTEGER)
ORDER BY t.end_id DESC LIMIT sqlc.arg(page_size);

-- name: covered_tool_rounds :one
SELECT count(*) AS rounds FROM (
    SELECT sum(CASE kind WHEN 'tool_call' THEN 1 ELSE -1 END) OVER (ORDER BY event_id) AS pending
    FROM session_messages
    WHERE turn_id = sqlc.arg(turn) AND event_id <= sqlc.arg(through_id)
      AND kind IN ('tool_call', 'tool_result')
) WHERE pending = 0;
