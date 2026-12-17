-- name: read_dialogue :many
SELECT event_id, turn_id, kind, phase, coalesce(content, '') AS content
FROM session_events
WHERE session_id = sqlc.arg(session) AND event_id >= sqlc.arg(from_id)
  AND kind IN ('message_received', 'assistant', 'turn_failed')
ORDER BY event_id LIMIT sqlc.arg(page_size);

-- name: routing_candidates :many
WITH candidates AS (
    SELECT s.id, coalesce(s.title, s.auto_title) AS title, s.summary,
           (SELECT turn_id FROM pending_turns WHERE session_id = s.id) AS active_turn,
           (SELECT max(event_id) FROM session_activity WHERE session_id = s.id) AS activity
    FROM sessions AS s
    WHERE s.kind = 'worker' AND s.deleted_at IS NULL AND (
        s.id = sqlc.arg(term) OR sqlc.arg(term) = ''
        OR instr(lower(coalesce(s.title, s.auto_title)), lower(sqlc.arg(term)))
        OR instr(lower(s.summary), lower(sqlc.arg(term)))
        OR EXISTS (
            SELECT 1 FROM session_events AS e
            WHERE e.session_id = s.id AND e.kind IN ('message_received', 'assistant', 'turn_failed')
              AND instr(lower(e.content), lower(sqlc.arg(term)))
        )
    )
    ORDER BY active_turn IS NOT NULL DESC, activity DESC, s.id LIMIT 20
), excerpts AS (
    SELECT event_id, substr(content, 1, 320) AS content FROM session_events
)
SELECT c.id, substr(c.title, 1, 120) AS title, substr(c.summary, 1, 320) AS summary,
       first.content AS opening, outcome.content AS latest_outcome, active.content AS active_instruction
FROM candidates AS c
LEFT JOIN excerpts AS first ON first.event_id = (
    SELECT min(event_id) FROM session_events WHERE session_id = c.id AND kind = 'message_received'
)
LEFT JOIN excerpts AS outcome ON outcome.event_id = coalesce(
    (SELECT CASE f.kind WHEN 'turn_failed' THEN f.event_id ELSE (
        SELECT max(a.event_id) FROM session_events AS a
        WHERE a.turn_id = f.turn_id AND a.session_id = c.id AND a.kind = 'assistant'
    ) END FROM session_events AS f
    WHERE f.session_id = c.id AND f.kind IN ('turn_succeeded', 'turn_failed')
    ORDER BY f.event_id DESC LIMIT 1),
    (SELECT max(event_id) FROM session_events WHERE session_id = c.id AND kind = 'assistant')
)
LEFT JOIN excerpts AS active ON active.event_id = (
    SELECT max(event_id) FROM session_events
    WHERE c.active_turn IS NOT NULL AND session_id = c.id AND kind = 'message_received'
)
ORDER BY c.active_turn IS NOT NULL DESC, c.activity DESC, c.id;
