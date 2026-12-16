-- name: read_turns :many
WITH turns AS (
    SELECT event_id FROM session_events
    WHERE session_id = sqlc.arg(session) AND kind = 'turn_started'
    ORDER BY event_id LIMIT sqlc.arg(turn_count) OFFSET sqlc.arg(turn_offset)
)
SELECT t.event_id AS turn_id, e.kind, substr(e.content, 1, 1600) AS content
FROM turns AS t JOIN turn_items AS e ON e.turn_id = t.event_id
WHERE e.session_id = sqlc.arg(session) AND e.kind IN ('message_received', 'assistant', 'turn_finished')
  AND e.content IS NOT NULL
  AND NOT (e.kind = 'turn_finished' AND EXISTS (
      SELECT 1 FROM session_events AS parent
      WHERE parent.event_id = e.parent_id AND parent.kind = 'assistant' AND parent.content = e.content
  ))
ORDER BY t.event_id, e.position LIMIT 100;

-- name: routing_candidates :many
WITH candidates AS (
    SELECT s.id, coalesce(s.title, s.auto_title) AS title, s.summary,
           (SELECT max(turn_id) FROM open_turns WHERE session_id = s.id) AS active_turn,
           (SELECT max(event_id) FROM session_activity WHERE session_id = s.id) AS activity
    FROM sessions AS s
    WHERE s.kind = 'worker' AND s.deleted_at IS NULL AND (
        s.id = sqlc.arg(term) OR sqlc.arg(term) = ''
        OR instr(lower(coalesce(s.title, s.auto_title)), lower(sqlc.arg(term)))
        OR instr(lower(s.summary), lower(sqlc.arg(term)))
        OR EXISTS (
            SELECT 1 FROM session_events AS e
            WHERE e.session_id = s.id AND e.kind IN ('message_received', 'assistant', 'turn_finished')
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
    (SELECT max(event_id) FROM session_events WHERE session_id = c.id AND kind = 'turn_finished'),
    (SELECT max(event_id) FROM session_events WHERE session_id = c.id AND kind = 'assistant')
)
LEFT JOIN excerpts AS active ON active.event_id = (
    SELECT max(event_id) FROM turn_items
    WHERE turn_id = c.active_turn AND session_id = c.id AND kind = 'message_received'
)
ORDER BY c.active_turn IS NOT NULL DESC, c.activity DESC, c.id;
