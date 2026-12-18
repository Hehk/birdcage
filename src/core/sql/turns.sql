-- name: start_turn :exec
INSERT INTO turns (turn_id, session_id, input_id, tail_id)
VALUES (sqlc.arg(turn), sqlc.arg(session), sqlc.arg(input_id), sqlc.arg(input_id));

-- name: turn_state :one
SELECT input_id, tail_id, end_id FROM turns WHERE turn_id = sqlc.arg(turn) AND session_id = sqlc.arg(session);

-- name: router_source :one
SELECT input_id FROM turns WHERE session_id = 'router' AND turn_id = sqlc.arg(turn);

-- name: advance_turn :one
UPDATE turns SET tail_id = sqlc.arg(event_id)
WHERE turn_id = sqlc.arg(turn) AND session_id = sqlc.arg(session) AND tail_id = sqlc.arg(parent) AND end_id IS NULL
RETURNING turn_id;

-- name: finish_turn :exec
UPDATE turns SET end_id = sqlc.arg(event_id), outcome = CAST(sqlc.arg(outcome) AS TEXT) WHERE turn_id = sqlc.arg(turn);
