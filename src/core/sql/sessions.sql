-- name: create_session :one
INSERT INTO session_events (session_id, kind, content, created_at)
SELECT sqlc.arg(id), 'session_state',
       json_object('kind', CASE sqlc.arg(id) WHEN 'router' THEN 'router' ELSE 'worker' END,
                   'title', CASE sqlc.arg(id) WHEN 'router' THEN 'Router' END,
                   'auto_title', '', 'summary', '', 'created_at', stamp, 'updated_at', stamp, 'deleted_at', NULL), stamp
FROM (SELECT strftime('%Y-%m-%dT%H:%M:%fZ', 'now') AS stamp)
WHERE NOT EXISTS (SELECT 1 FROM sessions WHERE id = sqlc.arg(id))
RETURNING event_id;

-- name: session_info :one
SELECT * FROM sessions WHERE id = sqlc.arg(id);

-- name: require_worker :one
SELECT id FROM sessions WHERE id = sqlc.arg(id) AND kind = 'worker';

-- name: require_live_worker :one
SELECT id FROM sessions WHERE id = sqlc.arg(id) AND kind = 'worker' AND deleted_at IS NULL;

-- name: needs_initial_metadata :one
SELECT id FROM sessions
WHERE id = sqlc.arg(session) AND kind = 'worker' AND auto_title = '' AND (
    SELECT min(event_id) FROM session_events
    WHERE session_id = sqlc.arg(session) AND kind = 'turn_started'
) = CAST(sqlc.arg(turn) AS INTEGER);

-- name: save_initial_metadata :exec
INSERT INTO session_events (session_id, kind, content, created_at)
SELECT id, 'session_state', json_set(payload,
       '$.auto_title', CASE WHEN auto_title = '' THEN CAST(sqlc.arg(title) AS TEXT) ELSE auto_title END,
       '$.summary', CASE WHEN summary = '' THEN CAST(sqlc.arg(summary) AS TEXT) ELSE summary END,
       '$.updated_at', strftime('%Y-%m-%dT%H:%M:%fZ', 'now')), strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM session_snapshots
WHERE id = sqlc.arg(session) AND kind = 'worker' AND deleted_at IS NULL
  AND ((auto_title = '' AND sqlc.arg(title) != '') OR (summary = '' AND sqlc.arg(summary) != ''));

-- name: rename_session :exec
INSERT INTO session_events (session_id, kind, content, created_at)
SELECT id, 'session_state', json_set(payload, '$.title', CAST(sqlc.narg(title) AS TEXT),
       '$.updated_at', strftime('%Y-%m-%dT%H:%M:%fZ', 'now')), strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM session_snapshots
WHERE id = sqlc.arg(id) AND kind = 'worker' AND deleted_at IS NULL AND title IS NOT sqlc.narg(title);

-- name: delete_session :exec
INSERT INTO session_events (session_id, kind, content, created_at)
SELECT id, 'session_state', json_set(payload,
       '$.deleted_at', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
       '$.updated_at', strftime('%Y-%m-%dT%H:%M:%fZ', 'now')), strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
FROM session_snapshots
WHERE id = sqlc.arg(id) AND kind = 'worker' AND deleted_at IS NULL;

-- name: list_sessions :many
WITH active AS (
    SELECT *, CAST(coalesce((
        SELECT max(event_id) FROM session_activity WHERE session_id = sessions.id
    ), 0) AS INTEGER) AS activity
    FROM sessions WHERE deleted_at IS NULL
)
SELECT * FROM active
WHERE CAST(sqlc.arg(cursor_id) AS TEXT) = '' OR (kind = 'worker' AND (
    sqlc.arg(cursor_id) = 'router' OR activity < CAST(sqlc.arg(activity) AS INTEGER)
    OR (activity = sqlc.arg(activity) AND id > sqlc.arg(cursor_id))
))
ORDER BY kind = 'router' DESC, activity DESC, id LIMIT sqlc.arg(page_size);
