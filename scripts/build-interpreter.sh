#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
pin=2622062
checksum=1051e5958e70957775ebd1426542e609d61fc5d923f1624842a4e08e5c742d9a
out="$root/build/repl"
default="$out/interpreter.wasm"
store="$root/.tools/roc-interpreters"
work="$out/roc-$pin"
mkdir -p "$work" "$store"
exec 9>"$out/.interpreter.lock"
flock 9

stage="$work/stage"
publish=
next=
trap 'rm -rf -- "$stage" "$publish" "$next"' EXIT
publish=$(mktemp -d "$store/.publish.XXXXXX")

sha256() {
    local sum
    sum=$(sha256sum < "$1") || return
    printf '%s\n' "${sum%% *}"
}

publish_file() {
    if [[ ! -e "$2" && ! -L "$2" ]]; then
        ln -T -- "$1" "$2"
    fi
    if [[ ! -f "$2" || -L "$2" ]] || ! cmp -s -- "$1" "$2"; then
        printf 'Interpreter store mismatch: %s\n' "$2" >&2
        return 1
    fi
}

archive_interpreter() {
    local wasm=$1 hash copy saved
    hash=$(sha256 "$wasm")
    [[ $hash =~ ^[0-9a-f]{64}$ ]]
    copy=$(mktemp -d "$publish/version.XXXXXX")
    saved="$store/$hash.wasm"
    install -m 644 -- "$wasm" "$copy/wasm"
    install -m 644 -- "$wasm.LICENSE" "$copy/LICENSE"
    if [[ $(sha256 "$copy/wasm") != "$hash" ]]; then
        printf 'Interpreter changed while archiving: %s\n' "$wasm" >&2
        return 1
    fi
    # Publish the binary only after its license is in place.
    publish_file "$copy/LICENSE" "$saved.LICENSE"
    publish_file "$copy/wasm" "$saved"
}

if [[ -e "$default" || -L "$default" ]]; then
    archive_interpreter "$default"
fi
archive=${ROC_SOURCE_ARCHIVE:-"$work/source.tar.gz"}
if [[ ! -f "$archive" && -z ${ROC_SOURCE_ARCHIVE:-} ]]; then
    curl -fL --retry 3 "https://codeload.github.com/roc-lang/roc/tar.gz/$pin" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -

rm -rf "$stage"
mkdir "$stage"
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
next=$(mktemp -d "$out/.interpreter.XXXXXX")
install -m 644 "$stage/out/interpreter.wasm" "$next/interpreter.wasm"
install -m 644 "$stage/out/interpreter.wasm.LICENSE" "$next/interpreter.wasm.LICENSE"
archive_interpreter "$next/interpreter.wasm"
mv -fT "$next/interpreter.wasm.LICENSE" "$default.LICENSE"
mv -fT "$next/interpreter.wasm" "$default"
