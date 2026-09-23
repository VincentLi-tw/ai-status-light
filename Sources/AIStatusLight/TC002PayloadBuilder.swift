import Foundation

enum TC002PayloadBuilder {
    private static let animations: [ActivityState: String] = [
        .generating: "data:image/gif;base64,R0lGODlhCQAJAIEAAAAaMwAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQIEgAAACwAAAAACQAJAAAIGwADCBxIsKBBAAgLIlxIcGHCgQ4BKHxosKLBgAAh+QQIEgAAACwAAAAACQAJAIEATJkAAAAAAAAAAAAIHwADCBxIUCCAgwUPKhyosKHBhggDQIwo0SHBhQUzBgQAIfkECBIAAAAsAAAAAAkACQCBAID/AAAAAAAAAAAACB4AAwgEQFDgQIIIARxMqJChw4cQGzpcmNBgAIQGAwIAIfkECBIAAAAsAAAAAAkACQCBAEyZAAAAAAAAAAAACB8AAwgcSFAggIMFDyocqLChwYYIA0CMKNEhwYUFMwYEADs=",
        .needsAttention: "data:image/gif;base64,R0lGODlhCQAJAIEAAP+wAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQIKgAAACwAAAAACQAJAAAIHgADCARAUOBAgggBHEyokKHDhxAbOlyY0GAAhAYDAgAh+QQIGgAAACwAAAAACQAJAIEAAAAAAAAAAAAAAAAIEQABCBxIsKDBgwgTKlzIcGBAADs=",
        .completed: "data:image/gif;base64,R0lGODlhCQAJAIEAAAD/ZgAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQIEQAAACwAAAAACQAJAAAIHgADCARAUOBAgggBHEyokKHDhxAbOlyY0GAAhAYDAgAh+QQIEQAAACwAAAAACQAJAIEAiDMAAAAAAAAAAAAIHwADCBxIUCCAgwUPKhyosKHBhggDQIwo0SHBhQUzBgQAIfkECDIAAAAsAAAAAAkACQCBAP9mAAAAAAAAAAAACB4AAwgEQFDgQIIIARxMqJChw4cQGzpcmNBgAIQGAwIAOw==",
        .error: "data:image/gif;base64,R0lGODlhCQAJAIEAAP8gIAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQIEgAAACwAAAAACQAJAAAIHgADCARAUOBAgggBHEyokKHDhxAbOlyY0GAAhAYDAgAh+QQIEAAAACwAAAAACQAJAIEAAAAAAAAAAAAAAAAIEQABCBxIsKDBgwgTKlzIcGBAADs="
    ]

    static func makePayload(
        readings: [AppReading],
        chatGPTUsage: ChatGPTUsage? = nil,
        claudeUsage: ClaudeUsage? = nil,
        duration: Int = 3_600
    ) throws -> Data {
        let states = Dictionary(uniqueKeysWithValues: readings.map { ($0.app, $0.state) })
        let chatGPTState = states[.chatGPT] ?? .notRunning
        let claudeState = states[.claude] ?? .notRunning

        let text: [[String: Any]] = [
            label("GPT", rect: [0, 0, 26, 6]),
            label("CLAUDE", rect: [26, 0, 26, 6])
        ]
        var image: [[String: Any]] = []
        var draw: [[String: Any]] = [
            ["dl": [25, 0, 25, 15, "#202020"]]
        ]

        appendIndicator(
            state: chatGPTState,
            centerX: 13,
            imageX: 9,
            image: &image,
            draw: &draw
        )
        if let chatGPTUsage {
            appendUsageBars(fiveHour: chatGPTUsage.fiveHour, weekly: chatGPTUsage.weekly, xOffset: 0, draw: &draw)
        }

        appendIndicator(
            state: claudeState,
            centerX: 39,
            imageX: 35,
            image: &image,
            draw: &draw
        )
        if let claudeUsage {
            // Right-aligned (47/50) instead of mirroring GPT's left margin --
            // "CLAUDE" is wide enough that the left edge collided with the text.
            appendUsageBars(fiveHour: claudeUsage.fiveHour, weekly: claudeUsage.weekly, xOffset: 47, draw: &draw)
        }

        let payload: [String: Any] = [
            "duration": duration,
            "text": text,
            "image": image,
            "draw": draw
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    private static func label(_ content: String, rect: [Int]) -> [String: Any] {
        [
            "content": content,
            "fontHeight": 5,
            "align": "center",
            "valign": "top",
            "rect": rect,
            "color": "#FFFFFF"
        ]
    }

    private static func appendIndicator(
        state: ActivityState,
        centerX: Int,
        imageX: Int,
        image: inout [[String: Any]],
        draw: inout [[String: Any]]
    ) {
        if let animation = animations[state] {
            image.append([
                "data": animation,
                "position": [imageX, 7]
            ])
            return
        }

        draw.append([
            "dfc": [centerX, 11, 3, staticColor(for: state)]
        ])
    }

    /// Two vertical usage bars (5-hour, then weekly) drawn in the left margin
    /// of a half (xOffset 0 for GPT, 26 for Claude), next to that half's
    /// centered label/icon, so the icon keeps its full size and animation.
    /// Fills bottom-up like a thermometer, aligned to the icon's own row
    /// span (y7-15).
    private static func appendUsageBars(
        fiveHour: UsageWindow,
        weekly: UsageWindow,
        xOffset: Int,
        draw: inout [[String: Any]]
    ) {
        appendVerticalBar(percentUsed: fiveHour.percentUsed, x: xOffset, draw: &draw)
        appendVerticalBar(percentUsed: weekly.percentUsed, x: xOffset + 3, draw: &draw)
    }

    private static func appendVerticalBar(
        percentUsed: Int,
        x: Int,
        draw: inout [[String: Any]]
    ) {
        let trackTop = 7
        let trackHeight = 9
        draw.append(["df": [x, trackTop, 2, trackHeight, "#202020"]])

        let clamped = max(0, min(100, percentUsed))
        let filledHeight = max(clamped > 0 ? 1 : 0, trackHeight * clamped / 100)
        guard filledHeight > 0 else { return }
        let filledTop = trackTop + trackHeight - filledHeight
        draw.append(["df": [x, filledTop, 2, filledHeight, barColor(percentUsed: clamped)]])
    }

    private static func barColor(percentUsed: Int) -> String {
        switch percentUsed {
        case ..<70: return "#1D9E75"
        case 70..<90: return "#EF9F27"
        default: return "#E24B4A"
        }
    }

    private static func staticColor(for state: ActivityState) -> String {
        switch state {
        case .notRunning: return "#101010"
        case .idle: return "#FFFFFF"
        case .generating: return "#0080FF"
        case .needsAttention: return "#FFB000"
        case .completed: return "#00FF66"
        case .error: return "#FF2020"
        case .inaccessible: return "#A000FF"
        }
    }
}
