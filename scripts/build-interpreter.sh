#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
pin=2622062
checksum=1051e5958e70957775ebd1426542e609d61fc5d923f1624842a4e08e5c742d9a
work="$root/build/repl/roc-$pin"
mkdir -p "$work"
exec 9>"$work/build.lock"
flock 9
archive=${ROC_SOURCE_ARCHIVE:-"$work/source.tar.gz"}
if [[ ! -f "$archive" && -z ${ROC_SOURCE_ARCHIVE:-} ]]; then
    curl -fL --retry 3 "https://codeload.github.com/roc-lang/roc/tar.gz/$pin" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -

stage="$work/stage"
rm -rf "$stage"
mkdir "$stage"
trap 'rm -rf "$stage"' EXIT
tar -xzf "$archive" --strip-components=1 -C "$stage"
patch --batch --fuzz=0 -d "$stage" -p1 < platform/interpreter/upstream.patch
install -m 644 platform/interpreter/*.zig "$stage/src/echo_platform/"
for role in worker router; do
    mkdir -p "$stage/src/echo_platform/$role"
    install -m 644 platform/repl/"$role"/{main,Tools}.roc "$stage/src/echo_platform/$role/"
done

nix develop --no-write-lock-file .#tools -c bash -c '
    cd "$1"
    zig build build-birdcage-interpreter --cache-dir "$2/cache" --prefix "$1/out" -Dcompiler-version=2026-11-04-2622062 -Doptimize=ReleaseSmall
' bash "$stage" "$work"
{
    printf 'Roc source: https://github.com/roc-lang/roc/tree/%s\n\n' "$pin"
    cat "$stage/LICENSE"
    printf '\n'
    cat "$stage/legal_details"
} > "$stage/out/interpreter.wasm.LICENSE"
mv "$stage/out/interpreter.wasm.LICENSE" "$root/build/repl/interpreter.wasm.LICENSE"
mv "$stage/out/interpreter.wasm" "$root/build/repl/interpreter.wasm"
