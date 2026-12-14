-- name: create_session :exec
INSERT INTO worker_sessions (id, created_at, updated_at)
VALUES (sqlc.arg(id), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));

-- name: session_info :one
SELECT id, title, auto_title, created_at, updated_at, deleted_at, summary
FROM worker_sessions WHERE id = sqlc.arg(id);

-- name: require_session :one
SELECT id FROM worker_sessions WHERE id = sqlc.arg(id);

-- name: require_live_session :one
SELECT id FROM worker_sessions WHERE id = sqlc.arg(id) AND deleted_at IS NULL;

-- name: needs_initial_metadata :one
SELECT id FROM worker_sessions
WHERE id = sqlc.arg(session) AND auto_title = '' AND (
    SELECT min(event_id) FROM worker_session_events
    WHERE session_id = sqlc.arg(session) AND kind = 'turn_started'
) = CAST(sqlc.arg(turn) AS INTEGER);

-- name: save_initial_metadata :exec
UPDATE worker_sessions
SET auto_title = CASE WHEN auto_title = '' THEN sqlc.arg(title) ELSE auto_title END,
    summary = CASE WHEN summary = '' THEN sqlc.arg(summary) ELSE summary END,
    updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
WHERE id = sqlc.arg(session)
  AND ((auto_title = '' AND sqlc.arg(title) != '') OR (summary = '' AND sqlc.arg(summary) != ''));

-- name: rename_session :one
UPDATE worker_sessions
SET title = sqlc.narg(title),
    updated_at = CASE WHEN title IS NOT sqlc.narg(title)
        THEN strftime('%Y-%m-%dT%H:%M:%fZ', 'now') ELSE updated_at END
WHERE id = sqlc.arg(id) AND deleted_at IS NULL
RETURNING id, title, auto_title, created_at, updated_at, deleted_at, summary;

-- name: delete_session :exec
UPDATE worker_sessions
SET deleted_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
WHERE id = sqlc.arg(id) AND deleted_at IS NULL;

-- name: list_sessions :many
WITH sessions AS (
    SELECT *, CAST(coalesce((
        SELECT max(event_id) FROM worker_session_events WHERE session_id = worker_sessions.id
    ), 0) AS INTEGER) AS activity
    FROM worker_sessions WHERE deleted_at IS NULL
)
SELECT id, title, auto_title, created_at, updated_at, deleted_at, summary, activity
FROM sessions
WHERE activity < CAST(sqlc.arg(activity) AS INTEGER)
   OR (activity = sqlc.arg(activity) AND id > sqlc.arg(cursor_id))
   OR sqlc.arg(cursor_id) = ''
ORDER BY activity DESC, id LIMIT sqlc.arg(page_size);
