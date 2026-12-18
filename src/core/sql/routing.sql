-- name: routing_candidates :many
WITH candidates AS (
    SELECT s.id, coalesce(s.title, s.auto_title) AS title, s.summary, s.open_turn_id, s.activity
    FROM sessions AS s
    WHERE s.kind = 'worker' AND s.deleted_at IS NULL AND (
        s.id = sqlc.arg(term) OR sqlc.arg(term) = ''
        OR instr(lower(coalesce(s.title, s.auto_title)), lower(sqlc.arg(term)))
        OR instr(lower(s.summary), lower(sqlc.arg(term)))
        OR EXISTS (
            SELECT 1 FROM public_session_messages AS m
            WHERE m.session_id = s.id AND instr(lower(m.content), lower(sqlc.arg(term)))
        )
    )
    ORDER BY s.open_turn_id IS NOT NULL DESC, s.activity DESC, s.id LIMIT 20
), excerpts AS (
    SELECT event_id, substr(content, 1, 320) AS content FROM public_session_messages
)
SELECT c.id, substr(c.title, 1, 120) AS title, substr(c.summary, 1, 320) AS summary,
       first.content AS opening, outcome.content AS latest_outcome, active.content AS active_instruction
FROM candidates AS c
LEFT JOIN excerpts AS first ON first.event_id = (
    SELECT min(event_id) FROM public_session_messages WHERE session_id = c.id AND kind = 'message_received'
)
LEFT JOIN excerpts AS outcome ON outcome.event_id = coalesce(
    (SELECT (SELECT max(m.event_id) FROM public_session_messages AS m WHERE m.turn_id = t.turn_id)
     FROM turns AS t WHERE t.session_id = c.id AND t.end_id IS NOT NULL ORDER BY t.turn_id DESC LIMIT 1),
    (SELECT max(event_id) FROM public_session_messages WHERE session_id = c.id AND kind = 'assistant')
)
LEFT JOIN excerpts AS active ON active.event_id = (
    SELECT max(event_id) FROM public_session_messages
    WHERE c.open_turn_id IS NOT NULL AND session_id = c.id AND kind = 'message_received'
)
ORDER BY c.open_turn_id IS NOT NULL DESC, c.activity DESC, c.id;
