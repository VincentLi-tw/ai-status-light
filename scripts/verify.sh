#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h:h}"
VERIFICATION_DIR="$(mktemp -d)"
trap 'rm -rf "$VERIFICATION_DIR"' EXIT

cd "$PROJECT_DIR"

# Everything the TC002 test binaries need from the app.
TC002_SOURCES=(
  Sources/AIStatusLight/Models.swift
  Sources/AIStatusLight/TC002Artwork.swift
  Sources/AIStatusLight/TC002PayloadBuilder.swift
  Sources/AIStatusLight/TC002AnimationStyle.swift
  Sources/AIStatusLight/TC002GIF.swift
)

swiftc \
  $TC002_SOURCES \
  Tests/TC002PayloadVerification/main.swift \
  -o "$VERIFICATION_DIR/tc002-payload-tests"

"$VERIFICATION_DIR/tc002-payload-tests"

swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/StateClassifier.swift \
  Tests/StateClassifierVerification/main.swift \
  -o "$VERIFICATION_DIR/state-classifier-tests"

"$VERIFICATION_DIR/state-classifier-tests"

swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/ActivityTransition.swift \
  Tests/ActivityTransitionVerification/main.swift \
  -o "$VERIFICATION_DIR/activity-transition-tests"

"$VERIFICATION_DIR/activity-transition-tests"

swift build -c release

swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/Diagnostics.swift \
  Tests/DiagnosticsPrivacyVerification/main.swift \
  -o "$VERIFICATION_DIR/diagnostics-privacy-tests"

"$VERIFICATION_DIR/diagnostics-privacy-tests" "$PROJECT_DIR"

# Hook / session state tests (docs/test-specs/hooks-state.md).
swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/SessionSignal.swift \
  Sources/AIStatusLight/SessionStateResolver.swift \
  Sources/AIStatusLight/HookInstaller.swift \
  Sources/AIStatusLight/HookEventStore.swift \
  Sources/AIStatusLight/CodexRolloutReader.swift \
  Tests/HookStateVerification/main.swift \
  -o "$VERIFICATION_DIR/hook-state-tests"

# A throwaway home, so a faulty implementation cannot reach the real one.
mkdir -p "$VERIFICATION_DIR/hook-home"
HOME="$VERIFICATION_DIR/hook-home" CFFIXED_USER_HOME="$VERIFICATION_DIR/hook-home" \
  "$VERIFICATION_DIR/hook-state-tests" "$PROJECT_DIR"

# AX optional (docs/test-specs/ax-optional.md)
swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/StateClassifier.swift \
  Sources/AIStatusLight/AccessibilitySettings.swift \
  Sources/AIStatusLight/AccessibilityGate.swift \
  Sources/AIStatusLight/ComposerScope.swift \
  Tests/AXOptionalVerification/main.swift \
  -o "$VERIFICATION_DIR/ax-optional-tests"

"$VERIFICATION_DIR/ax-optional-tests" "$PROJECT_DIR"

# Official usage tests (docs/test-specs/official-usage.md).
USAGE_TESTS="Tests/OfficialUsageVerification"
USAGE_SOURCES=(
  Sources/AIStatusLight/Models.swift
  Sources/AIStatusLight/UsageSupport.swift
  Sources/AIStatusLight/ClaudeUsageReading.swift
  Sources/AIStatusLight/ClaudeStatuslineBridge.swift
  Sources/AIStatusLight/ClaudeUsageFetcher.swift
  Sources/AIStatusLight/CodexAppServerClient.swift
  Sources/AIStatusLight/ChatGPTUsageFetcher.swift
)

swiftc $USAGE_SOURCES "$USAGE_TESTS/main.swift" -o "$VERIFICATION_DIR/official-usage-tests"

# The usage tests run with an isolated HOME and PATH, inside a sandbox that
# denies the network, the real Claude/Codex data, the Keychain and installed CLIs.
USAGE_HOME="$VERIFICATION_DIR/usage-home"
mkdir -p "$USAGE_HOME/tmp"
REAL_HOME="${HOME:A}"
cat > "$VERIFICATION_DIR/usage.sb" <<SANDBOX
(version 1)
(allow default)
(deny network*)
(deny file-read* file-write*
  (subpath "$REAL_HOME/.claude") (literal "$REAL_HOME/.claude.json")
  (subpath "$REAL_HOME/.codex") (subpath "$REAL_HOME/Library/Keychains"))
(deny process-exec*
  (subpath "/opt/homebrew") (subpath "/usr/local") (subpath "$REAL_HOME/.local"))
(deny mach-lookup
  (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))
SANDBOX

env -i PATH=/usr/bin:/bin HOME="$USAGE_HOME" CFFIXED_USER_HOME="$USAGE_HOME" \
  TMPDIR="$USAGE_HOME/tmp/" LANG=en_US.UTF-8 \
  /usr/bin/sandbox-exec -f "$VERIFICATION_DIR/usage.sb" \
  "$VERIFICATION_DIR/official-usage-tests" "$PROJECT_DIR"

# TC002 animation style tests (docs/test-specs/animation-style.md).
ANIMATION_TESTS="Tests/TC002AnimationVerification"

# The committed goldens must still match the history they were frozen from
# (skipped where that history is unavailable, e.g. a shallow clone).
if git cat-file -e d99cba0^{commit} 2>/dev/null && git cat-file -e c03be41^{commit} 2>/dev/null; then
  mkdir -p "$VERIFICATION_DIR/goldens"
  "$ANIMATION_TESTS/make-goldens.sh" "$VERIFICATION_DIR/goldens"
  diff -r "$VERIFICATION_DIR/goldens" "$ANIMATION_TESTS/Golden"
fi

swiftc \
  $TC002_SOURCES \
  $ANIMATION_TESTS/Golden/*.swift \
  "$ANIMATION_TESTS/main.swift" \
  -o "$VERIFICATION_DIR/tc002-animation-tests"

# A failure here still lets the display mode tests below run.
TC002_FAILED=0
"$VERIFICATION_DIR/tc002-animation-tests" "$PROJECT_DIR" || TC002_FAILED=1

# TC002 meter/icon display mode tests (docs/test-specs/display-modes.md).
DISPLAY_TESTS="Tests/TC002DisplayModeVerification"

if git cat-file -e a0349cc^{commit} 2>/dev/null; then
  mkdir -p "$VERIFICATION_DIR/display-goldens"
  "$DISPLAY_TESTS/make-goldens.sh" "$VERIFICATION_DIR/display-goldens"
  diff -r "$VERIFICATION_DIR/display-goldens" "$DISPLAY_TESTS/Golden"
fi

swiftc \
  $TC002_SOURCES \
  $DISPLAY_TESTS/Golden/*.swift \
  "$DISPLAY_TESTS/GIFDecoder.swift" \
  "$DISPLAY_TESTS/main.swift" \
  -o "$VERIFICATION_DIR/tc002-display-tests"

"$VERIFICATION_DIR/tc002-display-tests" "$PROJECT_DIR" || TC002_FAILED=1

(( TC002_FAILED == 0 ))

# Release / TEST build tests (docs/test-specs/release-build.md).
swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/SessionSignal.swift \
  Sources/AIStatusLight/HookInstaller.swift \
  Sources/AIStatusLight/ClaudeStatuslineBridge.swift \
  Tests/BuildVariantVerification/main.swift \
  -o "$VERIFICATION_DIR/build-variant-tests"

"$VERIFICATION_DIR/build-variant-tests"

Tests/ReleaseBuildVerification/run.sh

echo "AI Status Light verification passed"
