import Foundation

enum VerificationError: Error {
    case failed(String)
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw VerificationError.failed(message) }
}

func snapshot(_ buttonTexts: [String]) -> AccessibilitySnapshot {
    AccessibilitySnapshot(
        appIsRunning: true,
        isAccessible: true,
        processIdentifier: 123,
        probes: buttonTexts.map { UIProbe(role: "AXButton", text: $0, enabled: true) }
    )
}

do {
    try require(
        StateClassifier.classify(
            snapshot([]),
            localClaudeTurnInProgress: true
        ) == .generating,
        "Local Claude turn telemetry must report generating"
    )
    try require(
        StateClassifier.classify(snapshot(["Idle 深折扣產品的核准流程 button"])) == .idle,
        "A Claude sidebar conversation title containing 核准 must remain idle"
    )
    try require(
        StateClassifier.classify(snapshot(["More options for 深折扣產品的核准流程 pop up button"])) == .idle,
        "A sidebar More options button containing 核准 must remain idle"
    )
    try require(
        StateClassifier.classify(snapshot(["Allow once button"])) == .needsAttention,
        "Allow once must request attention"
    )
    try require(
        StateClassifier.classify(snapshot(["Always allow button"])) == .needsAttention,
        "Always allow must request attention"
    )
    try require(
        StateClassifier.classify(snapshot(["確認執行 button"])) == .needsAttention,
        "A concise Chinese confirmation action must request attention"
    )
    try require(
        StateClassifier.classify(snapshot(["Stop response button"])) == .generating,
        "A Stop response control must indicate generation"
    )
    try require(
        StateClassifier.classify(snapshot(["Idle How to stop generating button"])) == .idle,
        "A sidebar title containing stop generating must remain idle"
    )
    try require(
        StateClassifier.classify(snapshot(["Skip button"])) == .needsAttention,
        "Claude's interactive question must request attention"
    )
    try require(
        StateClassifier.classify(snapshot(["Idle Skip meeting button"])) == .idle,
        "A sidebar title beginning with Skip must remain idle"
    )

    print("State classifier verification passed")
} catch {
    fputs("State classifier verification failed: \(error)\n", stderr)
    exit(1)
}
