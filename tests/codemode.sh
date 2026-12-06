#!/usr/bin/env bash
# Offline tests against the compiled Roc worker, real compiler and sandbox.
set -euo pipefail
root=$(mktemp -d)
pid=
stop_worker() {
    if [[ -n $pid ]]; then
        kill -KILL "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
        pid=
    fi
}
trap 'stop_worker; rm -rf -- "$root"' EXIT

invoke() { timeout 25 build/worker-test "${3:-run}" "$ws" "$1" "$2" > "$out"; }
expect_failure() {
    local status=0
    invoke "$@" || status=$?
    [[ $status == 1 ]] # Fixture error, not timeout, signal or missing executable.
}
await_file() {
    local end=$((SECONDS + 20))
    until [[ -f $1 ]]; do
        kill -0 "$pid" && (( SECONDS < end )) || return 1
        sleep .01
    done
}
journal() {
    local logs=("$dir"/runs/*/*.jsonl)
    [[ ${#logs[@]} == 1 && -f ${logs[0]} ]] || return 1
    printf '%s\n' "${logs[0]}"
}
lose_last_records() {
    local log
    log=$(journal)
    head -n "-$1" "$log" > "$dir/prefix"
    mv "$dir/prefix" "$log"
}

crash_before_reply() {
    local body=$'path = Tools.read!("index.txt")?\nTools.read!(path.trim())' log
    printf ' second.txt ' > "$ws/index.txt"
    printf old > "$ws/second.txt"
    build/worker-test stop-before-reply "$ws" 1 "$body" & pid=$!
    await_file "$ws/ready"
    expect_failure 1 "$body" # Still owned by the first process.
    stop_worker
    log=$(journal)
    printf '{"tool_re' >> "$log"
    printf missing > "$ws/index.txt"
    printf 'changed after crash 🐦\n\0hello' > "$ws/second.txt"
    { cat "$ws/second.txt"; printf '\n'; } > "$dir/expected"
    for _ in 1 2; do
        invoke 1 "$body"
        cmp "$dir/expected" "$out"
    done
    cmp <(printf 'second.txt\n') "$ws/trace"
    invoke 2 "$body"
    grep -q '^Error: ' "$out"
    printf 'bad complete line\n' >> "$log"
    expect_failure 1 "$body"
}

pinned_artifact() {
    local body='Tools.read!("x")' log guest
    printf original > "$ws/x"
    invoke pinned "$body"
    log=$(journal); guest="$(dirname "$log")/guest"
    # Appending a byte changes the hash without making the ELF unexecutable.
    chmod u+w "$guest"
    printf X >> "$guest"
    invoke pinned "$body" # Synced finish doesn't need the binary.
    grep -Fxq original "$out"
    lose_last_records 1
    expect_failure pinned "$body" 2>"$dir/error"
    grep -Fxq ArtifactChanged "$dir/error"
    cmp <(printf 'x\n') "$ws/trace"
}

unfinished_mutation() {
    # Stop after the append is visible but while the Bash call is still running.
    local body='Tools.bash!("printf x >> count; if test ! -e resume; then touch ready; sleep 60; fi; cat count")'
    build/worker-test live "$ws" retry "$body" & pid=$!
    await_file "$ws/ready"
    stop_worker
    cmp <(printf x) "$ws/count"
    touch "$ws/resume"
    invoke retry "$body" live
    grep -Fxq xx "$out"
    lose_last_records 1
    invoke retry "$body" live
    grep -Fxq xx "$out"
    cmp <(printf xx) "$ws/count"
}

recorded_error() {
    local body=$'_ = Tools.read!("x")?\nTools.read!("x")'
    invoke twice "$body" sequence
    grep -Fxq 'Error: gone' "$out"
    lose_last_records 1
    invoke twice "$body"
    grep -Fxq 'Error: gone' "$out"
    cmp <(printf 'x\nx\n') "$ws/trace"
}

read_confinement() {
    printf outside > "$dir/secret"
    ln -s "$dir/secret" "$ws/link"
    for path in link ../secret . /etc/passwd; do
        invoke "$path" "Tools.read!(\"$path\")" live
        grep -q '^Error: ' "$out"
    done
    invoke bad 'not_a_defined_function(1)'
    grep -q 'compilation failed' "$out"
    grep -Eq 'codemode\.roc:[0-9]+:[0-9]+' "$out"
}

replay_mutations() {
    local body=$'_ = Tools.write!("x", "old")?\n_ = Tools.edit!("x", "old", "new")?\nTools.read!("x")'
    invoke mutations "$body" live
    grep -Fxq new "$out"
    lose_last_records 2
    printf changed > "$ws/x"
    invoke mutations "$body" live
    grep -Fxq changed "$out"
}

mutation_confinement() {
    printf original > "$dir/secret"
    ln -s "$dir/secret" "$ws/link"
    for path in link ../secret "$dir/secret"; do
        invoke "write:$path" "Tools.write!(\"$path\", \"replaced\")" live
        grep -q '^Error: ' "$out"
        invoke "edit:$path" "Tools.edit!(\"$path\", \"original\", \"changed\")" live
        grep -q '^Error: ' "$out"
    done
    cmp <(printf original) "$dir/secret"
    printf 'repeat repeat' > "$ws/x"
    invoke edit 'Tools.edit!("x", "repeat", "x")' live
    grep -q 'more than once' "$out"
    cmp <(printf 'repeat repeat') "$ws/x"
}

bash_confinement() {
    printf outside > "$dir/secret"
    ln -s "$dir/secret" "$ws/link"
    local body='Tools.bash!("set -eu; test \"$PWD\" = /workspace; test ! -e link; test ! -e ../runs; test ! -v BIRDCAGE_TEST_SECRET; printf x >> count; cat count; echo stderr >&2; readlink /proc/self/ns/net; exit 7")'
    BIRDCAGE_TEST_SECRET=private invoke shell "$body" live
    grep -Fxq 'exit status: 7' "$out"
    grep -Fxq xstderr "$out"
    grep -Eq '^net:\[[0-9]+\]$' "$out"
    if grep -Fxq "$(readlink /proc/self/ns/net)" "$out"; then return 1; fi
    cp "$out" "$dir/first"
    lose_last_records 1
    invoke shell "$body" live
    cmp "$dir/first" "$out"
    cmp <(printf x) "$ws/count"
}

bash_parent_death() {
    build/worker-test live "$ws" shell 'Tools.bash!("(sleep 1; touch survived) & touch ready; wait")' & pid=$!
    await_file "$ws/ready"
    stop_worker
    sleep 1.2
    [[ ! -e $ws/survived ]]
}

runaway_guest() {
    printf go > "$ws/count"
    expect_failure loop $'n = Tools.read!("count")?\nvar $i : U64\nvar $i = 0\nwhile n == "go" {\n    $i = $i + 1\n}\nOk($i.to_str())'
    invoke other 'Ok("alive")'
    grep -Fxq alive "$out"
}

parent_restart() {
    local session_ws="$dir/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/workspace"
    mkdir -p "$session_ws"
    printf before > "$session_ws/index.txt"
    build/worker-test start "$dir" & pid=$!
    await_file "$dir/ready"
    stop_worker
    printf after > "$session_ws/index.txt"
    timeout 20 build/worker-test resume "$dir"
    sqlite3 -batch -bail "$dir/sessions.sqlite3" > "$out" <<'SQL'
SELECT kind, quote(content) FROM worker_session_events
WHERE kind IN ('tool_call', 'tool_result', 'turn_finished') ORDER BY kind;
SELECT count(*) FROM worker_codemode_v1;
SQL
    diff -u - "$out" <<'EXPECTED'
tool_call|NULL
tool_result|'before'
turn_finished|'recovered answer'
0
EXPECTED
}

description() {
    build/worker-test description > "$out"
    { printf '%s\n\n%s\n' 'Write only the body of Roc main! in source. Birdcage supplies the app, platform, imports and braces. No Markdown fences. Your platform' '```roc'; cat codemode-platform/Tools.roc; printf '%s\n' '```'; } | cmp - "$out"
}

for test in description crash_before_reply pinned_artifact unfinished_mutation recorded_error read_confinement replay_mutations mutation_confinement bash_confinement bash_parent_death runaway_guest parent_restart; do
    echo "codemode: $test"
    dir="$root/$test"; ws="$dir/workspace"; out="$dir/output"
    mkdir -p "$ws"
    touch "$ws/trace"
    "$test"
done
