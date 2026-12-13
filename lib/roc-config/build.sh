#!/usr/bin/env bash
set -euo pipefail

app=${1:?usage: build.sh APP OUTPUT}
output=${2:?usage: build.sh APP OUTPUT}
platform=$(dirname "$0")
roc=${ROC:-roc}
glue=${ROC_ZIG_GLUE:-$(dirname "$(command -v "$roc")")/ZigGlue.roc}
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT

"$roc" glue "$glue" "$build" "$platform/main.roc"
"$roc" build --opt=dev --target=x64glibc --output="$build/app.a" "$app"
zig build-obj -lc -O ReleaseSmall -fcompiler-rt --dep abi \
    -Mroot="$platform/host.zig" -Mabi="$build/roc_platform_abi.zig" -femit-bin="$build/host.o"
"${CC:-cc}" "$build/host.o" "$build/app.a" -no-pie -Wl,-z,noexecstack -lm -o "$output"
