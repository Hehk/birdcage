-- name: create_session :exec
INSERT INTO worker_sessions (id, created_at, updated_at)
VALUES (sqlc.arg(id), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));

-- name: session_info :one
SELECT id, title, auto_title, created_at, updated_at, deleted_at, summary
FROM worker_sessions WHERE id = sqlc.arg(id);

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
WHERE CAST(sqlc.arg(cursor_id) AS TEXT) = ''
   OR activity < CAST(sqlc.arg(activity) AS INTEGER)
   OR (activity = CAST(sqlc.arg(activity) AS INTEGER) AND id > sqlc.arg(cursor_id))
ORDER BY activity DESC, id LIMIT sqlc.arg(page_size);
