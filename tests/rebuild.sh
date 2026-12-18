#!/usr/bin/env bash
set -euo pipefail

state=$(realpath "$(mktemp -d)")
trap 'rm -rf "$state"' EXIT
export XDG_STATE_HOME="$state"
db="$state/birdcage/sessions/sessions.sqlite3"
server=build/birdcage-server

"$server" migrate up
sqlite3 -bail "$db" <<'SQL'
INSERT INTO events (event_id, created_at, version, data) VALUES
(1, 't1', 1, '{"kind":"SessionCreated","payload":{"session_id":"router","kind":"Router","title":{"Some":"Router"}}}'),
(3, 't2', 1, '{"kind":"UserReceived","payload":{"session_id":"router","content":"start"}}'),
(4, 't3', 1, '{"kind":"TurnStarted","payload":{"session_id":"router","input_id":3}}'),
(5, 't4', 1, '{"kind":"AssistantMessage","payload":{"session_id":"router","turn_id":4,"parent_id":3,"content":"done","phase":"FinalAnswer"}}'),
(6, 't5', 1, '{"kind":"TurnSucceeded","payload":{"session_id":"router","turn_id":4,"parent_id":5,"input_id":3}}'),
(8, 't6', 1, '{"kind":"UserReceived","payload":{"session_id":"router","content":"next"}}');
SQL

"$server" rebuild

# Cross a replay page while the same receipt is still pending.
sqlite3 -bail "$db" <<'SQL'
WITH RECURSIVE ids(n) AS (VALUES(9) UNION ALL SELECT n+1 FROM ids WHERE n < 260)
INSERT INTO events (event_id, created_at, version, data)
SELECT n, 'later', 1, '{"kind":"UserReceived","payload":{"session_id":"router","content":"correction"}}' FROM ids;
SQL
"$server" rebuild
[[ $(sqlite3 "$db" 'SELECT pending_input_id, open_turn_id FROM sessions') == '8|' ]]
[[ $(sqlite3 "$db" 'SELECT content FROM session_messages ORDER BY event_id LIMIT 3') == $'start\ndone\nnext' ]]
[[ $(sqlite3 "$db" 'SELECT max(event_id) FROM session_messages') == 260 ]]
[[ $(sqlite3 "$db" 'SELECT created_at FROM sessions') == t1 ]]

# A bad event after a valid one must roll back the entire rebuild, including the clear.
sqlite3 -bail "$db" <<'SQL'
INSERT INTO events (event_id, created_at, version, data) VALUES
(261, 't7', 1, '{"kind":"TurnStarted","payload":{"session_id":"router","input_id":8}}'),
(262, 't8', 2, '{"kind":"FutureEvent","payload":{}}');
SQL
sqlite3 "$db" .dump >"$state/before"
if "$server" rebuild 2>"$state/error"; then exit 1; fi
grep -q 'event 262 version 2' "$state/error"
sqlite3 "$db" .dump | diff -u "$state/before" -
