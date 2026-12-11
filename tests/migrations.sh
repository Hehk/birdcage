#!/usr/bin/env bash
set -eu
state=$(mktemp -d)
trap 'rm -rf "$state"' EXIT
export XDG_STATE_HOME="$state"
unset OPENAI_API_KEY BIRDCAGE_API_TOKEN
folder="$state/birdcage/sessions"
migrate() { build/birdcage-server migrate "$@"; }
sql() { sqlite3 -batch -init /dev/null "$folder/sessions.sqlite3" "$1"; }
fail() { echo "migration test: $*" >&2; exit 1; }
reject() {
    local message=$1
    shift
    if migrate "$@" >"$state/log" 2>&1; then fail "unexpected success: $*"; fi
    grep -Fq "$message" "$state/log" || fail "expected error: $message"
}
index_count() { sql "SELECT count(*) FROM sqlite_schema WHERE name='chat_unrouted_sources'"; }
version() { sql 'SELECT max(number) FROM schema_migrations'; }

migrate up
latest=$(version)
sql "PRAGMA foreign_keys=ON;
INSERT INTO worker_sessions(id,created_at,updated_at) VALUES ('session',CURRENT_TIMESTAMP,CURRENT_TIMESTAMP);
INSERT INTO chat_events(role,content,created_at) VALUES ('user','hello',CURRENT_TIMESTAMP);
INSERT INTO worker_session_events(session_id,kind,source_chat_event_id,created_at) VALUES ('session','turn_started',1,CURRENT_TIMESTAMP);
INSERT INTO worker_session_events(session_id,kind,turn_id,parent_id,tool,call_id,created_at) VALUES ('session','tool_call',1,1,'read','call',CURRENT_TIMESTAMP);
INSERT INTO worker_session_events(session_id,kind,turn_id,parent_id,tool_call_event_id,content,created_at) VALUES ('session','tool_result',1,2,2,'output',CURRENT_TIMESTAMP);"
before=$(sql .dump)
migrate up
[[ $(sql .dump) == "$before" ]] || fail 'second startup changed the database'
reject 'No supported schema before version 1' down --to 0
[[ $(sql .dump) == "$before" ]] || fail 'refused downgrade changed the database'

migrate down --to 1
[[ $(version) == 1 && $(index_count) == 0 ]] || fail 'index or version not reverted'
sql "CREATE TRIGGER reject_migration BEFORE INSERT ON schema_migrations BEGIN SELECT RAISE(ABORT, 'test ledger failure'); END;"
reject 'test ledger failure' up
[[ $(version) == 1 && $(index_count) == 0 ]] || fail 'failed migration left partial changes'
sql 'DROP TRIGGER reject_migration'

# A violation found after recording the migration must roll back the ledger too.
sql 'PRAGMA foreign_keys=OFF; UPDATE worker_session_events SET parent_id=99 WHERE event_id=3'
reject 'Foreign key check failed' up
[[ $(version) == 1 && $(index_count) == 0 ]] || fail 'foreign key failure did not roll back'
sql 'UPDATE worker_session_events SET parent_id=2 WHERE event_id=3'
migrate up
[[ $(version) == "$latest" && $(index_count) == 1 ]] || fail 'index not reapplied'
[[ $(sql 'SELECT content FROM chat_events') == hello && $(sql 'SELECT content FROM worker_session_events WHERE turn_id=1 AND parent_id=2 AND tool_call_event_id=2') == output ]] || fail 'lost session data'

sql "INSERT INTO schema_migrations(number,name) SELECT max(number)+1, 'future' FROM schema_migrations"
before=$(sql .dump)
reject 'unknown to this binary' up
[[ $(sql .dump) == "$before" ]] || fail 'newer database changed'
sql "DELETE FROM schema_migrations WHERE name='future'; UPDATE schema_migrations SET name='unexpected' WHERE number=2"
before=$(sql .dump)
reject 'history mismatch' up
[[ $(sql .dump) == "$before" ]] || fail 'invalid history changed'

export XDG_STATE_HOME="$state/unversioned"
folder="$XDG_STATE_HOME/birdcage/sessions"
mkdir -p "$folder"
sql "CREATE TABLE old(value TEXT); INSERT INTO old VALUES ('keep me')"
before=$(sql .dump)
reject 'move the entire sessions directory aside' up
[[ $(sql .dump) == "$before" && $(sql 'PRAGMA journal_mode') == delete ]] || fail 'modified unversioned database'
echo 'Migration integration tests passed.'
