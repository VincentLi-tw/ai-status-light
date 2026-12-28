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

swiftc \
  Sources/AIStatusLight/ClaudeLocalState.swift \
  Tests/ClaudeLocalStateVerification/main.swift \
  -o "$VERIFICATION_DIR/claude-local-state-tests"

"$VERIFICATION_DIR/claude-local-state-tests"
swift build -c release

swiftc \
  Sources/AIStatusLight/Models.swift \
  Sources/AIStatusLight/Diagnostics.swift \
  Tests/DiagnosticsPrivacyVerification/main.swift \
  -o "$VERIFICATION_DIR/diagnostics-privacy-tests"

"$VERIFICATION_DIR/diagnostics-privacy-tests" "$PROJECT_DIR"

echo "AI Status Light verification passed"
