#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/outputs/CodexUsage.app"
CACHE="${TMPDIR:-/tmp}/codex-usage-module-cache"

mkdir -p "$CACHE" "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/outputs/CodexUsage.app/Contents/Resources/CodexUsage.icns" "$APP/Contents/Resources/CodexUsage.icns" 2>/dev/null || true

CLANG_MODULE_CACHE_PATH="$CACHE" xcrun clang \
  -fobjc-arc \
  -fmodules \
  -mmacosx-version-min=13.0 \
  "$ROOT/src/CodexUsage.m" \
  -o "$APP/Contents/MacOS/CodexUsage" \
  -framework Cocoa

codesign --force --deep --sign - "$APP"
