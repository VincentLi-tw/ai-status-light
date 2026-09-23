import Foundation

final class ClaudeLocalState {
    struct Activity: Equatable {
        let waitingForUserInput: Bool
        let turnInProgress: Bool

        static let inactive = Activity(
            waitingForUserInput: false,
            turnInProgress: false
        )
    }

    private let storeDirectory: URL
    private var cachedSignature = ""
    private var cachedText = ""

    init(storeDirectory: URL? = nil) {
        self.storeDirectory = storeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/Local Storage/leveldb")
    }

    func currentActivity() -> Activity {
        guard let text = loadStoreText() else { return .inactive }
        return Self.activity(in: text)
    }

    static func isWaitingForUserInput(in text: String) -> Bool {
        activity(in: text).waitingForUserInput
    }

    static func activity(in text: String) -> Activity {
        guard let conversationID = mostRecentlyOpenedConversationID(in: text) else {
            return .inactive
        }

        let shownAt = latestEventTimestamp(
            named: "claudeai.widget.shown",
            conversationID: conversationID,
            in: text
        )
        let sentAt = latestEventTimestamp(
            named: "claudeai.message.sent",
            conversationID: conversationID,
            in: text
        )
        let clickedAt = latestEventTimestamp(
            named: "claudeai.widget.clicked",
            conversationID: conversationID,
            in: text
        )
        let completedAt = latestEventTimestamp(
            named: "claudeai.message.perceived_ttlt",
            conversationID: conversationID,
            in: text
        )
        let firstTextAt = latestEventTimestamp(
            named: "claudeai.message.first_text",
            conversationID: conversationID,
            in: text
        )

        let latestAnswerAt = [sentAt, clickedAt].compactMap { $0 }.max()
        let waitingForUserInput = shownAt.map { shown in
            latestAnswerAt == nil || shown > latestAnswerAt!
        } ?? false

        // Normal prompts finish with perceived_ttlt. AskUserQuestion answers
        // continue the existing assistant message, so Claude emits widget.clicked
        // followed by first_text but no second perceived_ttlt event.
        let normalTurnInProgress = sentAt.map { sent in
            completedAt == nil || sent > completedAt!
        } ?? false
        let widgetTurnInProgress = clickedAt.map { clicked in
            firstTextAt == nil || clicked > firstTextAt!
        } ?? false
        let turnInProgress = !waitingForUserInput
            && (normalTurnInProgress || widgetTurnInProgress)

        return Activity(
            waitingForUserInput: waitingForUserInput,
            turnInProgress: turnInProgress
        )
    }

    private func loadStoreText() -> String? {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: storeDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates = files.compactMap { url -> (URL, Date, Int)? in
            guard ["log", "ldb"].contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: keys),
                  let modified = values.contentModificationDate,
                  let size = values.fileSize else {
                return nil
            }
            return (url, modified, size)
        }
        .sorted { $0.1 < $1.1 }
        .suffix(12)

        let signature = candidates
            .map { "\($0.0.path):\($0.1.timeIntervalSince1970):\($0.2)" }
            .joined(separator: "|")
        if signature == cachedSignature {
            return cachedText
        }

        let maxBytesPerFile: UInt64 = 4 * 1_024 * 1_024
        let chunks = candidates.compactMap { item -> String? in
            guard let handle = try? FileHandle(forReadingFrom: item.0) else { return nil }
            defer { try? handle.close() }
            let length = (try? handle.seekToEnd()) ?? 0
            let start = length > maxBytesPerFile ? length - maxBytesPerFile : 0
            try? handle.seek(toOffset: start)
            guard let data = try? handle.readToEnd() else { return nil }
            return String(decoding: data, as: UTF8.self)
        }

        cachedText = chunks.joined(separator: "\n")
        cachedSignature = signature
        return cachedText
    }

    private static func mostRecentlyOpenedConversationID(in text: String) -> String? {
        let patterns = [
            #"\"u\":\"([0-9a-fA-F-]{36})\",\"at\":([0-9]{10,})"#,
            #"\[\"([0-9a-fA-F-]{36})\",([0-9]{10,})\]"#
        ]
        var latest: (id: String, timestamp: UInt64)?

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                guard let idRange = Range(match.range(at: 1), in: text),
                      let timestampRange = Range(match.range(at: 2), in: text),
                      let timestamp = UInt64(text[timestampRange]) else {
                    continue
                }
                if latest == nil || timestamp > latest!.timestamp {
                    latest = (String(text[idRange]), timestamp)
                }
            }
        }
        return latest?.id
    }

    private static func latestEventTimestamp(
        named eventName: String,
        conversationID: String,
        in text: String
    ) -> String? {
        let escapedName = NSRegularExpression.escapedPattern(for: eventName)
        let escapedID = NSRegularExpression.escapedPattern(for: conversationID)
        let pattern = "\\\"eventName\\\":\\\"\(escapedName)\\\"[\\s\\S]{0,12000}?"
            + "\\\"eventTimestamp\\\":\\\"([^\\\"]+)\\\"[\\s\\S]{0,12000}?"
            + "\\\"conversation_uuid\\\":\\\"\(escapedID)\\\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let timestampRange = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[timestampRange])
        }.max()
    }
}
