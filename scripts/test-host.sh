#!/usr/bin/env bash
set -euo pipefail
timeout 60 zig test -lc platform/scheduler_test.zig
for test in effects concurrency burst; do
    .tools/roc/roc build --opt=dev --target=x64glibc --output="build/lib$test.a" "tests/$test.roc"
    bash scripts/link.sh "build/lib$test.a" "build/$test"
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ln -s note "$tmp/link"
truncate -s 65537 "$tmp/large"
BIRDCAGE_UTF8_TEST=🦜 build/effects "$tmp"
[[ $(timeout 5 build/concurrency timer) == $'peer\nawake' ]]
python3 tests/overlap.py
python3 -B tests/reserve.py
python3 -B tests/sqlite_wait.py
python3 -B tests/direct_dispatch.py
