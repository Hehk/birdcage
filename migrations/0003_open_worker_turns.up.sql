CREATE VIEW open_worker_turns AS
SELECT started.session_id, started.event_id AS turn_id
FROM worker_session_events AS started
WHERE started.kind = 'turn_started' AND NOT EXISTS (
    SELECT 1 FROM worker_session_events AS finished
    WHERE finished.kind = 'turn_finished' AND finished.turn_id = started.event_id
);
