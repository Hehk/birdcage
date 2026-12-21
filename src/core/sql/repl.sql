-- name: repl_pin :one
SELECT bundle FROM repl_pins WHERE call_event_id = sqlc.arg(call_event_id);

-- name: save_repl_pin :one
INSERT INTO repl_pins (call_event_id, bundle) VALUES (sqlc.arg(call_event_id), sqlc.arg(bundle))
ON CONFLICT (call_event_id) DO UPDATE SET bundle = excluded.bundle WHERE repl_pins.bundle IS NULL
RETURNING call_event_id;

-- name: repl_replies :many
SELECT step, ok, text FROM repl_replies WHERE call_event_id = sqlc.arg(call_event_id) ORDER BY step;

-- name: append_repl_reply :exec
INSERT INTO repl_replies (call_event_id, step, ok, text, journal_bytes)
VALUES (sqlc.arg(call_event_id), sqlc.arg(step), sqlc.arg(ok), sqlc.arg(text),
    CAST(sqlc.arg(line_bytes) AS INTEGER) + CASE WHEN sqlc.arg(step) = 0 THEN 0 ELSE (
        SELECT journal_bytes FROM repl_replies
        WHERE call_event_id = sqlc.arg(call_event_id) AND step = sqlc.arg(step) - 1
    ) END);
