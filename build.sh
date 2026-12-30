#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_APP="$HOME/Applications/TinyDive.app"
BUILD_TMP="$SCRIPT_DIR/.build"
mkdir -p "$BUILD_TMP"

echo "Building tinydive-mcp..."
swiftc -O -swift-version 5 \
    -target arm64-apple-macosx13.0 \
    "$SCRIPT_DIR/Sources/Shared/Protocol.swift" \
    "$SCRIPT_DIR/Sources/MCPServer/main.swift" \
    -framework Foundation \
    -o "$BUILD_TMP/tinydive-mcp"

echo "Building TinyDive..."
swiftc -O -swift-version 5 \
    -target arm64-apple-macosx13.0 \
    "$SCRIPT_DIR/Sources/Shared/Protocol.swift" \
    "$SCRIPT_DIR"/Sources/App/*.swift \
    -framework AppKit \
    -framework SwiftUI \
    -framework Combine \
    -framework AVFoundation \
    -framework ApplicationServices \
    -framework Carbon \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework UniformTypeIdentifiers \
    -framework ServiceManagement \
    -o "$BUILD_TMP/TinyDive"

echo "Packaging $OUT_APP..."
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"
cp "$SCRIPT_DIR/Info.plist" "$OUT_APP/Contents/Info.plist"
cp "$BUILD_TMP/TinyDive" "$OUT_APP/Contents/MacOS/TinyDive"
cp "$BUILD_TMP/tinydive-mcp" "$OUT_APP/Contents/MacOS/tinydive-mcp"
chmod +x "$OUT_APP/Contents/MacOS/TinyDive" "$OUT_APP/Contents/MacOS/tinydive-mcp"

SIGN_ID="${TINYDIVE_SIGN_IDENTITY:--}"
echo "Signing with: $SIGN_ID"
codesign --force --deep --sign "$SIGN_ID" "$OUT_APP"
echo "Installed: $OUT_APP"
