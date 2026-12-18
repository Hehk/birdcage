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
RETURNING input_id;

-- name: finish_turn :exec
UPDATE turns SET end_id = sqlc.arg(event_id), outcome = CAST(sqlc.arg(outcome) AS TEXT) WHERE turn_id = sqlc.arg(turn);

-- name: successful_turns :many
SELECT CAST(end_id AS INTEGER) AS event_id FROM turns
WHERE session_id = sqlc.arg(session) AND outcome = 'succeeded';

-- name: insert_reasoning :exec
INSERT INTO reasoning_items (event_id, session_id, turn_id, content)
VALUES (sqlc.arg(event_id), sqlc.arg(session), sqlc.arg(turn), sqlc.arg(content));

-- name: conversation_reasoning :many
SELECT event_id, content FROM reasoning_items WHERE session_id = sqlc.arg(session);

-- name: insert_call :exec
INSERT INTO tool_calls (event_id, session_id, turn_id, call_id, source)
VALUES (sqlc.arg(event_id), sqlc.arg(session), sqlc.arg(turn), sqlc.arg(call_id), sqlc.arg(source));

-- name: insert_result :exec
INSERT INTO tool_results (event_id, call_event_id, output)
VALUES (sqlc.arg(event_id), sqlc.arg(call_event_id), sqlc.arg(output));

-- name: next_call :one
SELECT c.event_id, c.call_id, c.source FROM tool_calls AS c
WHERE c.turn_id = sqlc.arg(turn) AND NOT EXISTS (SELECT 1 FROM tool_results AS r WHERE r.call_event_id = c.event_id)
ORDER BY c.event_id LIMIT 1;

-- name: conversation_calls :many
SELECT event_id, call_id, source FROM tool_calls WHERE session_id = sqlc.arg(session);

-- name: conversation_results :many
SELECT r.event_id, r.call_event_id, r.output FROM tool_calls AS c JOIN tool_results AS r ON r.call_event_id = c.event_id
WHERE c.session_id = sqlc.arg(session);
