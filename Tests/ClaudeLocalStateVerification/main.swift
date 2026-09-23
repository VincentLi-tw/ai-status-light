import Foundation

enum VerificationError: Error {
    case failed(String)
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw VerificationError.failed(message) }
}

let conversation = "8ff59c59-4025-406f-aa25-8fe1a3b00036"
let opened = #"[{"u":"8ff59c59-4025-406f-aa25-8fe1a3b00036","at":1790158392302}]"#
let initialSend = #"{"eventName":"claudeai.message.sent","eventTimestamp":"2026-09-23T10:13:11.434Z","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#
let initialCompletion = #"{"eventName":"claudeai.message.perceived_ttlt","eventTimestamp":"2026-09-23T10:13:14.842Z","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#
let shown = #"{"eventName":"claudeai.widget.shown","eventTimestamp":"2026-09-23T10:13:14.720Z","widget_type":"ask_user_input","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#
let widgetAnswer = #"{"eventName":"claudeai.widget.clicked","eventTimestamp":"2026-09-23T10:27:18.613Z","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#
let widgetAnswerText = #"{"eventName":"claudeai.message.first_text","eventTimestamp":"2026-09-23T10:27:19.429Z","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#
let normalPrompt = #"{"eventName":"claudeai.message.sent","eventTimestamp":"2026-09-23T10:28:00.000Z","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#
let normalCompletion = #"{"eventName":"claudeai.message.perceived_ttlt","eventTimestamp":"2026-09-23T10:28:05.000Z","conversation_uuid":"8ff59c59-4025-406f-aa25-8fe1a3b00036"}"#

do {
    try require(
        ClaudeLocalState.activity(in: opened + initialSend + initialCompletion + shown)
            .waitingForUserInput,
        "A shown widget after the latest sent message must need attention"
    )
    try require(
        ClaudeLocalState.activity(
            in: opened + initialSend + initialCompletion + shown + widgetAnswer
        ) == .init(waitingForUserInput: false, turnInProgress: true),
        "A widget click must clear waiting and start Claude's next turn"
    )
    try require(
        ClaudeLocalState.activity(
            in: opened + initialSend + initialCompletion + shown + widgetAnswer + widgetAnswerText
        ) == .inactive,
        "The first widget-answer text must close a turn that has no second TTLT event"
    )
    try require(
        ClaudeLocalState.activity(
            in: opened + initialSend + initialCompletion + shown + widgetAnswer
                + widgetAnswerText + normalPrompt
        ).turnInProgress,
        "A normal sent message must start a new Claude turn"
    )
    try require(
        ClaudeLocalState.activity(
            in: opened + initialSend + initialCompletion + shown + widgetAnswer
                + widgetAnswerText + normalPrompt + normalCompletion
        ) == .inactive,
        "A normal Claude completion must return to idle"
    )
    print("Claude local state verification passed for \(conversation)")
} catch {
    fputs("Claude local state verification failed: \(error)\n", stderr)
    exit(1)
}
