import Foundation

enum StateClassifier {
    // Whole labels only: "Stop dictation" or "Stop sharing" is not generation.
    private static let generatingButtonLabels: Set<String> = [
        "stop", "stop generating", "stop response", "stop streaming",
        "stop answering", "stop responding", "cancel generation", "cancel response",
        "停止", "停止生成", "停止回應", "停止回答", "取消生成", "取消回應"
    ]

    private static let generatingStatusMarkers = [
        "claude is responding", "claude is thinking", "claude is generating",
        "chatgpt is responding", "chatgpt is thinking", "chatgpt is generating",
        "response in progress", "generating response", "thinking in progress",
        "正在回應", "正在回答", "正在思考", "正在生成", "正在產生回應"
    ]

    private static let attentionButtonPrefixes = [
        "allow", "allow once", "always allow", "approve", "review action", "run command",
        "允許", "批准", "核准", "執行指令"
    ]

    // Everyday button names. They mean a pending permission only when a reject
    // choice is offered next to them.
    private static let ambiguousButtonPrefixes = [
        "continue", "skip", "review", "confirm", "繼續", "略過", "確認"
    ]

    private static let rejectButtonLabels: Set<String> = [
        "deny", "reject", "don't allow", "拒絕", "不允許"
    ]

    // Claude exposes sidebar rows as buttons too. Their accessible labels begin
    // with these navigation actions and can contain words such as "核准" in a
    // conversation title, which must not be treated as a pending permission.
    private static let navigationButtonPrefixes = [
        "idle ", "mark as unread ", "more options ", "more options for "
    ]

    private static let errorMarkers = [
        "something went wrong", "network error", "connection error",
        "發生錯誤", "網路錯誤", "連線錯誤"
    ]

    static func classify(
        _ snapshot: AccessibilitySnapshot,
        localChatGPTTurnInProgress: Bool = false,
        localClaudeWaitingForInput: Bool = false,
        localClaudeTurnInProgress: Bool = false
    ) -> ActivityState {
        guard snapshot.appIsRunning else { return .notRunning }
        guard snapshot.isAccessible else { return .inaccessible }

        let buttons = snapshot.probes.filter {
            $0.role.localizedCaseInsensitiveContains("button") && $0.enabled != false
        }
        let allText = snapshot.probes.map(\.text)

        if allText.contains(where: { containsMarker($0, markers: errorMarkers) }) {
            return .error
        }

        let offersReject = buttons.contains { isRejectButton($0.text) }
        let attentionPrefixes = offersReject
            ? attentionButtonPrefixes + ambiguousButtonPrefixes
            : attentionButtonPrefixes
        if buttons.contains(where: { isAttentionButton($0.text, prefixes: attentionPrefixes) }) {
            return .needsAttention
        }

        if localClaudeWaitingForInput {
            return .needsAttention
        }

        if localClaudeTurnInProgress {
            return .generating
        }

        // The current ChatGPT desktop app persists a status-only projection
        // for active local turns. It remains available even when Chromium does
        // not expose the composer and its Stop button to macOS Accessibility.
        if localChatGPTTurnInProgress {
            return .generating
        }

        if allText.contains(where: { containsMarker($0, markers: generatingStatusMarkers) }) {
            return .generating
        }

        if buttons.contains(where: { isGeneratingButton($0.text) }) {
            return .generating
        }

        return .idle
    }

    private static func containsMarker(_ source: String, markers: [String]) -> Bool {
        let normalized = normalize(source)

        return markers.contains { normalized.contains(normalize($0)) }
    }

    private static func isRejectButton(_ source: String) -> Bool {
        let label = stripAccessibilityRole(from: normalize(source))
            .replacingOccurrences(of: "’", with: "'")
        return rejectButtonLabels.contains(label)
    }

    private static func isAttentionButton(_ source: String, prefixes: [String]) -> Bool {
        let normalized = normalize(source)

        guard !navigationButtonPrefixes.contains(where: { normalized.hasPrefix($0) }) else {
            return false
        }

        let label = stripAccessibilityRole(from: normalized)
        guard !label.isEmpty, label.count <= 64 else { return false }

        return prefixes.contains { prefix in
            let marker = normalize(prefix)

            if label == marker || label.hasPrefix(marker + " ") {
                return true
            }

            // Chinese action labels often join the verb and its short object
            // without spaces, e.g. "確認執行" or "允許一次".
            let isCJKMarker = marker.unicodeScalars.contains { $0.value > 0x7F }
            return isCJKMarker && label.hasPrefix(marker) && label.count <= marker.count + 12
        }
    }

    private static func isGeneratingButton(_ source: String) -> Bool {
        generatingButtonLabels.contains(stripAccessibilityRole(from: normalize(source)))
    }

    private static func stripAccessibilityRole(from source: String) -> String {
        var label = source
        for suffix in [" pop up button", " button"] where label.hasSuffix(suffix) {
            label.removeLast(suffix.count)
            label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if label.hasPrefix("button ") {
            label.removeFirst("button ".count)
        }
        return label.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalize(_ source: String) -> String {
        source
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
