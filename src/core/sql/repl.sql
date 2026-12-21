-- name: repl_program :one
SELECT bundle FROM repl_programs WHERE call_event_id = sqlc.arg(call_event_id);

-- name: save_repl_program :exec
INSERT INTO repl_programs (call_event_id, source, bundle)
VALUES (sqlc.arg(call_event_id), sqlc.arg(source), sqlc.arg(bundle));

-- name: repl_replies :many
SELECT step, ok, text FROM repl_replies WHERE call_event_id = sqlc.arg(call_event_id) ORDER BY step;

-- name: append_repl_reply :exec
INSERT INTO repl_replies (call_event_id, step, ok, text, journal_bytes)
VALUES (sqlc.arg(call_event_id), sqlc.arg(step), sqlc.arg(ok), sqlc.arg(text),
    CAST(sqlc.arg(reply_bytes) AS INTEGER) + CASE WHEN sqlc.arg(step) = 0 THEN 0 ELSE (
        SELECT journal_bytes FROM repl_replies
        WHERE call_event_id = sqlc.arg(call_event_id) AND step = sqlc.arg(step) - 1
    ) END);
