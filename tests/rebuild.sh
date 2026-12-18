#!/usr/bin/env bash
set -euo pipefail

state=$(realpath "$(mktemp -d)")
trap 'rm -rf "$state"' EXIT
export XDG_STATE_HOME="$state"
db="$state/birdcage/sessions/sessions.sqlite3"
server=build/birdcage-server

"$server" migrate up
sqlite3 -bail "$db" <<'SQL'
INSERT INTO events VALUES
(1, 't1', '{"version":1,"session":"router","fact":{"SessionCreated":{"kind":"Router","title":{"Some":"Router"}}}}'),
(3, 't2', '{"version":1,"session":"router","fact":{"UserReceived":"start"}}'),
(4, 't3', '{"version":1,"session":"router","fact":{"TurnStarted":3}}'),
(5, 't4', '{"version":1,"session":"router","fact":{"TurnAdvanced":{"turn":4,"parent":3,"step":{"Assistant":["done","FinalAnswer"]}}}}'),
(6, 't5', '{"version":1,"session":"router","fact":{"TurnAdvanced":{"turn":4,"parent":5,"step":{"Succeeded":3}}}}'),
(8, 't6', '{"version":1,"session":"router","fact":{"UserReceived":"next"}}');
SQL

"$server" rebuild

# Cross a replay page while the same receipt is still pending.
sqlite3 -bail "$db" <<'SQL'
WITH RECURSIVE ids(n) AS (VALUES(9) UNION ALL SELECT n+1 FROM ids WHERE n < 260)
INSERT INTO events SELECT n, 'later', '{"version":1,"session":"router","fact":{"UserReceived":"correction"}}' FROM ids;
SQL
"$server" rebuild
[[ $(sqlite3 "$db" 'SELECT pending_input_id, open_turn_id FROM sessions') == '8|' ]]
[[ $(sqlite3 "$db" 'SELECT content FROM session_messages ORDER BY event_id LIMIT 3') == $'start\ndone\nnext' ]]
[[ $(sqlite3 "$db" 'SELECT max(event_id) FROM session_messages') == 260 ]]
[[ $(sqlite3 "$db" 'SELECT created_at FROM sessions') == t1 ]]

# A bad event after a valid one must roll back the entire rebuild, including the clear.
sqlite3 -bail "$db" <<'SQL'
INSERT INTO events VALUES
(261, 't7', '{"version":1,"session":"router","fact":{"TurnStarted":8}}'),
(262, 't8', '{"version":2,"session":"router","fact":"future"}');
SQL
sqlite3 "$db" .dump >"$state/before"
if "$server" rebuild 2>"$state/error"; then exit 1; fi
grep -q 'event 262 version 2' "$state/error"
sqlite3 "$db" .dump | diff -u "$state/before" -
