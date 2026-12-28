#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h:h}"
VERIFICATION_DIR="$(mktemp -d)"
trap 'rm -rf "$VERIFICATION_DIR"' EXIT

cd "$PROJECT_DIR"

swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/TC002Artwork.swift \
  Sources/AIStatusLight/TC002PayloadBuilder.swift \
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

echo "AI Status Light verification passed"
