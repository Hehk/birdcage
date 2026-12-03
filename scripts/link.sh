#!/usr/bin/env bash
set -euo pipefail
libs=(libcurl libevent sqlite3)
pkg-config --atleast-version=8.8.0 libcurl
# Use the system C linker for both Roc archives and their native dependencies.
read -ra cflags <<< "$(pkg-config --cflags "${libs[@]}")"
read -ra ldflags <<< "$(pkg-config --libs "${libs[@]}")"
ldflags+=(-no-pie -Wl,-z,noexecstack)
if [[ $# == 0 ]]; then
    zig build-obj -fPIC -fcompiler-rt -lc "${cflags[@]}" --dep abi \
        -Mroot=platform/host.zig -Mabi=build/roc_platform_abi.zig -femit-bin=build/host.o
    "${CC:-cc}" build/host.o build/libapp.a "${ldflags[@]}" -lm -o build/birdcage
    "${CC:-cc}" build/host.o build/libserver.a "${ldflags[@]}" -lm -o build/birdcage-server
else
    "${CC:-cc}" build/host.o "$1" "${ldflags[@]}" -lm -o "$2"
fi
