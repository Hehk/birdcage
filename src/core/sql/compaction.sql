-- name: context_checkpoint :one
SELECT c.through_id, c.summary, c.turn_id, t.input_id AS preserve_from, c.rounds
FROM context_checkpoints AS c JOIN turns AS t ON t.session_id = c.session_id AND t.turn_id = c.turn_id
WHERE c.session_id = sqlc.arg(session);

-- name: save_context_checkpoint :one
INSERT INTO context_checkpoints (session_id, through_id, summary, turn_id, rounds)
VALUES (sqlc.arg(session), sqlc.arg(through_id), sqlc.arg(summary), sqlc.arg(turn), sqlc.arg(rounds))
ON CONFLICT (session_id) DO UPDATE SET through_id = excluded.through_id, summary = excluded.summary,
    turn_id = excluded.turn_id, rounds = excluded.rounds
WHERE excluded.through_id > context_checkpoints.through_id
RETURNING through_id;

-- name: clear_context_checkpoints :exec
DELETE FROM context_checkpoints;

-- name: model_input :one
SELECT t.turn_id, t.input_id, CAST(s.accepted_through_id AS INTEGER) AS through_id,
    CAST(s.accepted_reasoning_omitted AS INTEGER) AS reasoning_omitted,
    CAST(EXISTS (
        SELECT 1 FROM session_messages AS m
        WHERE m.turn_id = t.turn_id AND m.kind = 'tool_result' AND m.event_id <= s.accepted_through_id
    ) AS INTEGER) AS saw_tool_results
FROM sessions AS s
JOIN turns AS t ON t.session_id = s.id AND t.turn_id = s.accepted_turn_id
WHERE s.id = sqlc.arg(session) AND s.deleted_at IS NULL
  AND s.open_turn_id = CAST(sqlc.arg(turn) AS INTEGER);

-- name: last_non_direct_message :one
SELECT event_id FROM session_messages
WHERE session_id = sqlc.arg(session) AND kind <> 'user'
ORDER BY event_id DESC LIMIT 1;

-- name: save_model_input :one
UPDATE sessions SET accepted_turn_id = open_turn_id, accepted_through_id = CAST(sqlc.arg(through_id) AS INTEGER),
    accepted_input_tokens = sqlc.narg(input_tokens), accepted_reasoning_omitted = CAST(sqlc.arg(reasoning_omitted) AS INTEGER)
WHERE id = sqlc.arg(session) AND open_turn_id = CAST(sqlc.arg(turn) AS INTEGER)
  AND EXISTS (SELECT 1 FROM session_messages WHERE session_id = sessions.id AND event_id = CAST(sqlc.arg(through_id) AS INTEGER))
RETURNING id;

-- name: reset_model_input :one
UPDATE sessions SET accepted_turn_id = NULL, accepted_through_id = NULL,
    accepted_input_tokens = NULL, accepted_reasoning_omitted = NULL
WHERE id = sqlc.arg(session) AND deleted_at IS NULL
  AND accepted_through_id >= CAST(sqlc.arg(through_id) AS INTEGER)
RETURNING id;

-- name: closed_turns :many
SELECT t.turn_id, t.input_id, CAST(t.end_id AS INTEGER) AS end_id
FROM turns AS t
WHERE t.session_id = sqlc.arg(session) AND t.end_id IS NOT NULL
  AND t.end_id > CAST(sqlc.arg(after_id) AS INTEGER)
ORDER BY t.end_id DESC;
