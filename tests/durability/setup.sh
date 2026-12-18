#!/usr/bin/env bash
set -euo pipefail

mkdir -p .tools/hegel
cd .tools/hegel
release=https://github.com/hegeldev/hegel/releases/download/libhegel/0.53.7
fetch() {
    if ! echo "$3  $2" | sha256sum --check --status; then
        curl -fsSL --retry 3 "$release/$1" -o "$2.tmp"
        echo "$3  $2.tmp" | sha256sum --check
        mv "$2.tmp" "$2"
    fi
}
fetch hegel.h hegel.h 4ddd44a5dea2b1770e35869b75af0dd5faa5341eb6f6fd06fa71141234f1118e
fetch libhegel-linux-amd64.so libhegel.so 765bdc34e5155bf09ccd73dd66c984c126d5a46a336a76e9d5f0f0deedb4d770
