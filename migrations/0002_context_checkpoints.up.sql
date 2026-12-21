CREATE UNIQUE INDEX turn_ends ON turns(session_id, end_id);

CREATE TABLE context_checkpoints (
    session_id TEXT PRIMARY KEY NOT NULL,
    through_id INTEGER NOT NULL,
    summary TEXT NOT NULL,
    FOREIGN KEY (session_id, through_id) REFERENCES turns(session_id, end_id)
) STRICT;
