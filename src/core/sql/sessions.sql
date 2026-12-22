-- name: create_session :exec
INSERT INTO sessions (id, kind, title, created_at, updated_at)
VALUES (sqlc.arg(id), sqlc.arg(kind), sqlc.narg(title), sqlc.arg(stamp), sqlc.arg(stamp));

-- name: session_info :one
SELECT id, kind, title, auto_title, summary, created_at, updated_at, deleted_at FROM sessions WHERE id = sqlc.arg(id);

-- name: require_worker :one
SELECT id FROM sessions WHERE id = sqlc.arg(id) AND kind = 'worker';

-- name: require_live_worker :one
SELECT id FROM sessions WHERE id = sqlc.arg(id) AND kind = 'worker' AND deleted_at IS NULL;

-- name: save_initial_metadata :one
UPDATE sessions SET auto_title = sqlc.arg(title), summary = sqlc.arg(summary), updated_at = sqlc.arg(stamp)
WHERE id = sqlc.arg(id) RETURNING id;

-- name: rename_session :one
UPDATE sessions SET title = sqlc.narg(title), updated_at = sqlc.arg(stamp)
WHERE id = sqlc.arg(id) RETURNING id;

-- name: delete_session :one
UPDATE sessions SET deleted_at = CAST(sqlc.arg(stamp) AS TEXT), updated_at = sqlc.arg(stamp)
WHERE id = sqlc.arg(id) RETURNING id;

-- name: session_work :one
SELECT s.pending_input_id, s.open_turn_id, s.auto_title, first.turn_id AS first_turn_id
FROM sessions AS s
LEFT JOIN turns AS first ON first.turn_id = (
    SELECT min(turn_id) FROM turns WHERE session_id = s.id
)
WHERE s.id = sqlc.arg(session) AND s.deleted_at IS NULL;

-- name: pending_session :one
SELECT id FROM sessions WHERE id = sqlc.arg(id) AND deleted_at IS NULL AND pending_input_id IS NOT NULL;

-- name: pending_sessions :many
SELECT id FROM sessions WHERE deleted_at IS NULL AND pending_input_id IS NOT NULL ORDER BY id;

-- name: remember_input :exec
UPDATE sessions SET pending_input_id = sqlc.arg(input_id)
WHERE id = sqlc.arg(session) AND pending_input_id IS NULL;

-- name: record_activity :exec
UPDATE sessions SET activity = sqlc.arg(event_id) WHERE id = sqlc.arg(session);

-- name: set_open_turn :exec
UPDATE sessions SET open_turn_id = sqlc.arg(turn_id) WHERE id = sqlc.arg(session);

-- name: clear_session_work :exec
UPDATE sessions SET pending_input_id = NULL, open_turn_id = NULL WHERE id = sqlc.arg(session);

-- name: list_sessions :many
SELECT id, kind, title, auto_title, summary, created_at, updated_at, deleted_at, activity
FROM sessions
WHERE deleted_at IS NULL AND (CAST(sqlc.arg(cursor_id) AS TEXT) = '' OR (kind = 'worker' AND (
    sqlc.arg(cursor_id) = 'router' OR activity < sqlc.arg(activity)
    OR (activity = sqlc.arg(activity) AND id > sqlc.arg(cursor_id))
)))
ORDER BY kind = 'router' DESC, activity DESC, id LIMIT sqlc.arg(page_size);
