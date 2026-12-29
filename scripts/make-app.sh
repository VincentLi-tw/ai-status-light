#!/bin/zsh
# Usage: make-app.sh [release|test]   (default: release)
# Both use the release build configuration; they differ in name and bundle ID.
set -euo pipefail

PROJECT_DIR="${0:A:h:h}"
DIST_DIR="${AISL_DIST_DIR:-$PROJECT_DIR/dist}"

case "${1:-release}" in
  release)
    APP_NAME="AI Status Light"
    BUNDLE_ID="tw.vincent.ai-status-light"
    ;;
  test)
    APP_NAME="TEST AI Status Light"
    BUNDLE_ID="tw.vincent.ai-status-light.test"
    ;;
  *)
    echo "usage: $0 [release|test]" >&2
    exit 64
    ;;
esac

cd "$PROJECT_DIR"
BUILD_NUMBER="$(git rev-list --count HEAD)"
swift build -c release

APP_DIR="$DIST_DIR/$APP_NAME.app"
PLIST="$APP_DIR/Contents/Info.plist"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$PROJECT_DIR/.build/release/AIStatusLight" "$APP_DIR/Contents/MacOS/AIStatusLight"
chmod +x "$APP_DIR/Contents/MacOS/AIStatusLight"
cp "$PROJECT_DIR/Resources/Info.plist" "$PLIST"
plutil -replace CFBundleName -string "$APP_NAME" "$PLIST"
plutil -replace CFBundleDisplayName -string "$APP_NAME" "$PLIST"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$PLIST"

# Ad-hoc signature. The requirement names only the bundle ID so that macOS
# permissions survive rebuilds (see the README for what that does not protect).
codesign \
  --force \
  --deep \
  --sign - \
  --requirements "=designated => identifier \"$BUNDLE_ID\"" \
  "$APP_DIR"

VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST")"
ZIP="$DIST_DIR/${APP_NAME// /-}-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP_DIR" "$ZIP"

echo "$APP_DIR"
echo "$ZIP"
