#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h:h}"
DIST_DIR="$PROJECT_DIR/dist"
APP_DIR="$DIST_DIR/TEST AI Status Light.app"

cd "$PROJECT_DIR"
swift build -c release

mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"
cp "$PROJECT_DIR/.build/release/AIStatusLight" "$APP_DIR/Contents/MacOS/AIStatusLight"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$APP_DIR/Contents/MacOS/AIStatusLight"
codesign \
  --force \
  --deep \
  --sign - \
  --requirements '=designated => identifier "tw.vincent.ai-status-light.test"' \
  "$APP_DIR"

echo "$APP_DIR"
