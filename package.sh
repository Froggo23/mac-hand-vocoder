#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="$("$ROOT/build.sh")"
DIST_DIR="$ROOT/dist"
DMG_PATH="$DIST_DIR/Mac-Hand-Vocoder.dmg"
STAGING="$DIST_DIR/staging"

rm -rf "$STAGING" "$DMG_PATH"
mkdir -p "$STAGING" "$DIST_DIR"
cp -R "$APP_PATH" "$STAGING/"

hdiutil create \
  -volname "Mac Hand Vocoder" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

rm -rf "$STAGING"
echo "$DMG_PATH"
