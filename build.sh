#!/bin/bash
# Собирает универсальный (arm64 + x86_64) бинарник и упаковывает в .app.
set -euo pipefail
cd "$(dirname "$0")"

ARM="mywavebar.arm64"
X86="mywavebar.x86_64"
OUT="mywavebar"

swiftc -O -target arm64-apple-macos13  main.swift -o "$ARM"
swiftc -O -target x86_64-apple-macos13 main.swift -o "$X86"
lipo -create -output "$OUT" "$ARM" "$X86"
rm -f "$ARM" "$X86"

echo "built: $(pwd)/$OUT"
file "$OUT"

./package-app.sh

echo "run:   ./$OUT              (bare binary, dev mode)"
echo '       open "MyWaveBar Yandex Music.app"  (bundle)'
