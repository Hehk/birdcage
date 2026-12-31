#!/usr/bin/env bash
set -euo pipefail
server=$(realpath "$1")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

env -u BIRDCAGE_REPL "$server" seed "$work"
BIRDCAGE_REPL=interpreter "$server" record "$work"
env -u BIRDCAGE_REPL "$server" replay "$work"

mkdir -p "$work/build/repl"
cp build/repl/interpreter.wasm "$work/build/repl/interpreter.wasm"
# A valid custom section changes the artifact without changing its behavior.
printf '\000\002\001x' >> "$work/build/repl/interpreter.wasm"
(cd "$work" && env -u BIRDCAGE_REPL "$server" changed "$work")
