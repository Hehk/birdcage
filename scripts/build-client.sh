#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

wabt=${WABT_ROOT:?Run in the Nix client shell}
work=build/client/wasm
out=client/Sources/CBirdcage/generated
mkdir -p "$work"
generated=$(mktemp -d "$work/generated.XXXXXX")
trap 'rm -rf "$generated"' EXIT

roc=.tools/roc/roc
"$roc" glue .tools/roc/ZigGlue.roc "$work" platform/client/main.roc
# The LLVM modes emit SIMD, which would require shipping SIMDe with the C sources.
"$roc" build --target=wasm32 --opt=dev --output="$work/roc.a" src/client/main.roc
zig build-obj -O ReleaseSmall -target wasm32-freestanding --dep abi \
    -Mroot=platform/client/bridge.zig -Mabi="$work/roc_platform_abi.zig" -femit-bin="$work/bridge.o"
zig wasm-ld --threads=1 --no-entry --export-memory --strip-all --stack-first \
    -z stack-size=262144 --max-memory=67108864 \
    --export=alloc --export=events_path --export=message_body --export=page \
    "$work/bridge.o" "$work/roc.a" -o "$work/client.wasm"
"$wabt/bin/wasm2c" --disable-simd "$work/client.wasm" -n bc_client -o "$generated/bc_client.c"

runtime=$wabt/share/wabt/wasm2c
cp "$wabt/include/"wasm-rt{,-exceptions}.h "$runtime/"{wasm-rt-impl.h,*.inc} "$generated/"
# Included by runtime.c so the runtime's initial allocations can report OOM as a trap.
cp "$runtime/wasm-rt-impl.c" "$generated/wasm-rt-impl.inc"
cp "$runtime/wasm-rt-mem-impl.c" "$generated/wasm-rt-mem-impl.inc"
mkdir "$generated/licenses"
cp platform/client/LICENSE.{wabt,zig}.txt "$generated/licenses/"
cp .tools/roc/LICENSE "$generated/licenses/LICENSE.roc.txt"

rm -rf "$out"
mv "$generated" "$out"
