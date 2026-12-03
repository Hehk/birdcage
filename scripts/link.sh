#!/usr/bin/env bash
set -euo pipefail
libs=(sqlite3 libcurl)
pkg-config --atleast-version=7.85 libcurl
# Use the system C linker for both Roc archives and their native dependencies.
read -ra cflags <<< "$(pkg-config --cflags "${libs[@]}")"
read -ra ldflags <<< "$(pkg-config --libs "${libs[@]}")"
ldflags+=(-no-pie -Wl,-z,noexecstack)
if [[ $# == 0 ]]; then
    zig translate-c -lc "${cflags[@]}" platform/native.h >build/native.zig
    zig build-obj -fPIC -fcompiler-rt -lc "${cflags[@]}" --dep abi --dep native \
        -Mroot=platform/host.zig -Mabi=build/roc_platform_abi.zig -Mnative=build/native.zig -femit-bin=build/host.o
    "${CC:-cc}" build/host.o build/libapp.a "${ldflags[@]}" -lm -o build/birdcage
    "${CC:-cc}" build/host.o build/libserver.a "${ldflags[@]}" -lm -o build/birdcage-server
else
    "${CC:-cc}" build/host.o "$1" "${ldflags[@]}" -lm -o "$2"
fi
