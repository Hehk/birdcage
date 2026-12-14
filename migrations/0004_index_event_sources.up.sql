CREATE INDEX router_log_by_source ON chat_events(source_chat_event_id)
    WHERE role = 'model';

CREATE INDEX pending_inputs_by_source ON worker_session_events(source_chat_event_id)
    WHERE kind = 'message_received' AND parent_id IS NULL AND turn_id IS NULL;
