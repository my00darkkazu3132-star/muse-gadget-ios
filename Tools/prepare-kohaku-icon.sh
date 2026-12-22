#!/bin/bash
# こはく (fork): the app icon / avatar image is stored as base64 text
# (App/Resources/KohakuIcon.png.b64) because the fork is updated through
# a text-only push path. Decode it into the asset catalog before the
# Resources phase compiles it.
set -euo pipefail
ROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
B64="$ROOT/App/Resources/KohakuIcon.png.b64"
ICON_DIR="$ROOT/App/Resources/Assets.xcassets/AppIcon.appiconset"
AVATAR_DIR="$ROOT/App/Resources/Assets.xcassets/KohakuAvatar.imageset"
mkdir -p "$ICON_DIR" "$AVATAR_DIR"
if ! base64 -D -i "$B64" -o "$ICON_DIR/Kohaku-AppIcon-1024.png" 2>/dev/null; then
  base64 -d "$B64" > "$ICON_DIR/Kohaku-AppIcon-1024.png"
fi
cp "$ICON_DIR/Kohaku-AppIcon-1024.png" "$AVATAR_DIR/KohakuAvatar.png"
