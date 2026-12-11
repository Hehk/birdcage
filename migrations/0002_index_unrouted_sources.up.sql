CREATE INDEX chat_unrouted_sources ON chat_events(id)
    WHERE role IN ('user', 'worker') AND routed = 0;
