-- name: context_checkpoint :one
SELECT through_id, summary FROM context_checkpoints WHERE session_id = sqlc.arg(session);

-- name: save_context_checkpoint :exec
INSERT INTO context_checkpoints (session_id, through_id, summary)
VALUES (sqlc.arg(session), sqlc.arg(through_id), sqlc.arg(summary))
ON CONFLICT (session_id) DO UPDATE SET through_id = excluded.through_id, summary = excluded.summary;

-- name: clear_context_checkpoints :exec
DELETE FROM context_checkpoints;

-- name: second_latest_turn_end :one
SELECT end_id FROM turns
WHERE session_id = sqlc.arg(session) AND end_id IS NOT NULL
ORDER BY end_id DESC LIMIT 1 OFFSET 1;

-- name: require_turn_end :one
SELECT turn_id FROM turns WHERE session_id = sqlc.arg(session) AND end_id = sqlc.arg(through_id);
