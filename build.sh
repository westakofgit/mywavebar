#!/bin/bash
# Собирает универсальный (arm64 + x86_64) бинарник и упаковывает в .app.
set -euo pipefail
cd "$(dirname "$0")"

ARM="yandex-music-bar.arm64"
X86="yandex-music-bar.x86_64"
OUT="yandex-music-bar"

swiftc -O -target arm64-apple-macos13  main.swift -o "$ARM"
swiftc -O -target x86_64-apple-macos13 main.swift -o "$X86"
lipo -create -output "$OUT" "$ARM" "$X86"
rm -f "$ARM" "$X86"

echo "built: $(pwd)/$OUT"
file "$OUT"

./package-app.sh

echo "run:   ./$OUT                     (bare binary, dev mode)"
echo "       open './Yandex Music Bar.app'  (bundle)"
