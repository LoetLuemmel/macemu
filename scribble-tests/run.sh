#!/bin/sh
# Replay Scribble edit sequences against the strip's pure logic (ScribbleSpacingFilter +
# ScribbleEditor, the SCRIBBLE-PURE block of ScribbleInputView.swift) on a Mac.
set -e
cd "$(dirname "$0")"
SRC="../SheepShaver/src/MacOSX/PocketShaver/Swift/Overlay/Hidden input field/ScribbleInputView.swift"
OUT=$(mktemp -d)
{ echo "import Foundation"; sed -n '/SCRIBBLE-PURE-BEGIN/,/SCRIBBLE-PURE-END/p' "$SRC"; cat replay.swift; } > "$OUT/main.swift"
swiftc -O -o "$OUT/replay" "$OUT/main.swift" && "$OUT/replay"
