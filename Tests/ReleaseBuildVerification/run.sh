#!/bin/zsh
# Builds both apps into a temporary directory and inspects them
# (docs/test-specs/release-build.md). Nothing is installed or launched.
set -euo pipefail

PROJECT_DIR="${0:A:h:h:h}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export AISL_DIST_DIR="$WORK/dist"

fail() { echo "FAIL $1"; exit 1; }
plist() { /usr/bin/plutil -extract "$2" raw -o - "$1/Contents/Info.plist"; }

check_app() {  # app name id
  [[ "$(plist "$1" CFBundleName)" == "$2" ]] || fail "$2: CFBundleName"
  [[ "$(plist "$1" CFBundleDisplayName)" == "$2" ]] || fail "$2: CFBundleDisplayName"
  [[ "$(plist "$1" CFBundleIdentifier)" == "$3" ]] || fail "$2: CFBundleIdentifier"
  [[ "$(plist "$1" CFBundleShortVersionString)" == "1.0.0" ]] || fail "$2: version"
  [[ "$(plist "$1" CFBundleVersion)" == "$(git -C "$PROJECT_DIR" rev-list --count HEAD)" ]] \
    || fail "$2: build number"
  [[ -x "$1/Contents/MacOS/AIStatusLight" ]] || fail "$2: executable"
}

check_signature() {  # app id
  codesign --verify --deep --strict "$1" || fail "$2: signature"
  [[ "$(codesign -d -r- "$1" 2>/dev/null)" == "designated => identifier \"$2\"" ]] \
    || fail "$2: designated requirement"
}

check_zip() {  # zip app-name id
  [[ -f "$1" ]] || fail "missing $1"
  local entries="$(/usr/bin/zipinfo -1 "$1")"
  [[ -z "$(print -r -- "$entries" | grep -v "^$2.app/" || true)" ]] || fail "$1: extra entries"
  [[ -z "$(print -r -- "$entries" | grep '/\._' || true)" ]] || fail "$1: AppleDouble files"
  local out="$(mktemp -d "$WORK/unzip.XXXXXX")"
  /usr/bin/ditto -x -k "$1" "$out"
  check_signature "$out/$2.app" "$3"
}

RELEASE="$AISL_DIST_DIR/AI Status Light.app"
TEST="$AISL_DIST_DIR/TEST AI Status Light.app"
RELEASE_ID="tw.vincent.ai-status-light"
TEST_ID="tw.vincent.ai-status-light.test"

"$PROJECT_DIR/scripts/make-app.sh" bogus >/dev/null 2>&1 && fail "RB-01 accepted a bad argument"
[[ ! -e "$AISL_DIST_DIR" ]] || fail "RB-01 left output"
echo "PASS RB-01"

"$PROJECT_DIR/scripts/make-app.sh" >/dev/null
check_app "$RELEASE" "AI Status Light" "$RELEASE_ID"
echo "PASS RB-02"

"$PROJECT_DIR/scripts/make-app.sh" test >/dev/null
check_app "$TEST" "TEST AI Status Light" "$TEST_ID"
check_app "$RELEASE" "AI Status Light" "$RELEASE_ID"
echo "PASS RB-03"

check_signature "$RELEASE" "$RELEASE_ID"
check_signature "$TEST" "$TEST_ID"
echo "PASS RB-04"

check_zip "$AISL_DIST_DIR/AI-Status-Light-1.0.0.zip" "AI Status Light" "$RELEASE_ID"
check_zip "$AISL_DIST_DIR/TEST-AI-Status-Light-1.0.0.zip" "TEST AI Status Light" "$TEST_ID"
echo "PASS RB-05"

echo "Release build verification passed"
