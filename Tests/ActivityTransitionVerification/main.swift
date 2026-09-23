import Foundation

enum VerificationError: Error {
    case failed(String)
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw VerificationError.failed(message) }
}

do {
    try require(
        ActivityTransition.shouldShowCompletion(from: .generating, to: .idle),
        "Generating to idle must show completion"
    )
    try require(
        ActivityTransition.shouldShowCompletion(from: .needsAttention, to: .idle),
        "Answered user input must show completion even if polling missed generating"
    )
    try require(
        !ActivityTransition.shouldShowCompletion(from: nil, to: .idle),
        "Launching while idle must not show a false completion"
    )
    try require(
        !ActivityTransition.shouldShowCompletion(from: .needsAttention, to: .generating),
        "Answer submission must remain generating until the response finishes"
    )
    print("Activity transition verification passed")
} catch {
    fputs("Activity transition verification failed: \(error)\n", stderr)
    exit(1)
}
