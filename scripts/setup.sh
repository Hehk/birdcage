#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

roc_version=2026-11-04-2622062
roc_sha256=48ad051270b4a6585b3a246ed4f1374cc521ddd1f98b7e11820c6077bcad3071
glue_sha256=ff18757f6f1f360903bf581720fd1f7348a68d89719ed2a6633df33e3e323733
pins=$(printf '%s\n' "$roc_version" "$roc_sha256" "$glue_sha256")

mkdir -p .tools
tmp=$(mktemp -d .tools/setup.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

sqlc_version=1.31.1
sqlc_sha256=497ae4fcdfa64c5b0c311ffe4c2bd991e43991e82e5367792ed78bc2dca27354
if [[ ! -x .tools/sqlc || $(.tools/sqlc version) != "v$sqlc_version" ]]; then
    curl -fL --retry 3 --connect-timeout 15 "https://github.com/sqlc-dev/sqlc/releases/download/v$sqlc_version/sqlc_${sqlc_version}_linux_amd64.tar.gz" -o "$tmp/sqlc.tar.gz"
    printf '%s  %s\n' "$sqlc_sha256" "$tmp/sqlc.tar.gz" | sha256sum -c -
    tar -xzf "$tmp/sqlc.tar.gz" -C "$tmp" sqlc
    mv "$tmp/sqlc" .tools/sqlc
fi

if [[ -x .tools/roc/roc && -f .tools/roc/ZigGlue.roc && -f .tools/roc/pins ]] &&
    [[ $(<.tools/roc/pins) == "$pins" ]]; then
    exit 0
fi

curl -fL --retry 3 --connect-timeout 15 "https://github.com/roc-lang/nightlies/releases/download/nightly-$roc_version/roc_nightly-linux_x86_64-$roc_version.tar.gz" -o "$tmp/roc.tar.gz"
printf '%s  %s\n' "$roc_sha256" "$tmp/roc.tar.gz" | sha256sum -c -
mkdir "$tmp/roc"
tar -xzf "$tmp/roc.tar.gz" --strip-components=1 -C "$tmp/roc"

curl -fL --retry 3 --connect-timeout 15 "https://raw.githubusercontent.com/roc-lang/roc/${roc_version##*-}/src/glue/src/ZigGlue.roc" -o "$tmp/roc/ZigGlue.roc"
printf '%s  %s\n' "$glue_sha256" "$tmp/roc/ZigGlue.roc" | sha256sum -c -

mkdir -p .tools/roc
rm -f .tools/roc/pins
mv "$tmp/roc/"* .tools/roc/
printf '%s\n' "$pins" > .tools/roc/pins
