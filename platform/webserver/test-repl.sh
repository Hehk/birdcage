#!/usr/bin/env bash
set -euo pipefail
server=$(realpath "$1")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

env -u BIRDCAGE_REPL "$server" seed "$work"
mkdir -p "$work/build/repl" "$work/.tools/roc-interpreters"
cp "${BIRDCAGE_TEST_INTERPRETER:-build/repl/interpreter.wasm}" "$work/build/repl/interpreter.wasm"
cd "$work"

current=build/repl/interpreter.wasm
BIRDCAGE_REPL=interpreter "$server" record "$work"
digest=$(sha256sum "$current")
archive=".tools/roc-interpreters/${digest%% *}.wasm"
cp "$current" "$archive"
# A valid custom section changes the artifact without changing its behavior.
printf '\000\002\001x' >> "$current"
env -u BIRDCAGE_REPL "$server" replay "$work"
mv "$current" updated.wasm
env -u BIRDCAGE_REPL "$server" replay "$work"

rm "$archive"
cp updated.wasm "$current"
env -u BIRDCAGE_REPL "$server" missing "$work"
mv "$current" "$archive"
env -u BIRDCAGE_REPL "$server" mismatched "$work"
