import Foundation

enum TC002PayloadBuilder {
    // Redesigned 17 × 9, three-frame Claw animation matching TC002Artwork's
    // rounder mascot (round ears, blinking eyes, waving arm). Rendered from
    // this project's own pixel data, not a copied third-party or Anthropic GIF.
    private static let idleClawAnimation = "data:image/gif;base64,R0lGODlhEQAJAIEAAOZ+LrlRIAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQAIgAAACwAAAAAEQAJAAAINQAFCAQAQKBBAQQPDiTIsGFCgw4jOkRYkGLDhQ8lThyIUeLBghovcgzJUGGAAAJOClSpUmBAACH5BAAiAAAALAMAAAAOAAQAgeZ+LrlRIAAAAAAAAAgYAAEAEECwoECCAhMqVChgocOECB8yFBAQACH5BAAiAAAALAMAAAAOAAYAgeZ+LrlRIAAAAAAAAAggAAEAEECwoMCCAgQqXHiQIMOHAw0ydBgR4sKEFhVSDAgAOw=="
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
        duration: Int = 3_600,
        style: TC002AnimationStyle = .normal
    ) throws -> Data {
        let states = Dictionary(uniqueKeysWithValues: readings.map { ($0.app, $0.state) })
        let chatGPTState = states[.chatGPT] ?? .notRunning
        let claudeState = states[.claude] ?? .notRunning

        let text = TC002Artwork.labels(style: style).map { label($0.content, rect: $0.rect) }
        var image: [[String: Any]] = []
        var draw: [[String: Any]]
        switch style {
        case .normal:
            draw = [["dl": [25, 0, 25, 15, "#202020"]]]
        case .mascot:
            draw = TC002Artwork
                .rectangles(chatGPT: chatGPTState, claude: claudeState, style: .mascot)
                .map(drawCommand)
        }

        appendIndicator(
            state: chatGPTState,
            imageX: 9,
            image: &image,
            draw: &draw,
            app: .chatGPT,
            style: style
        )
        if let chatGPTUsage {
            appendUsageBars(fiveHour: chatGPTUsage.fiveHour, weekly: chatGPTUsage.weekly, xOffset: 0, draw: &draw)
        }

        appendIndicator(
            state: claudeState,
            imageX: 35,
            image: &image,
            draw: &draw,
            app: .claude,
            style: style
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
        imageX: Int,
        image: inout [[String: Any]],
        draw: inout [[String: Any]],
        app: AIApp,
        style: TC002AnimationStyle
    ) {
        if style == .mascot, app == .claude, state == .idle {
            image.append([
                "data": idleClawAnimation,
                "position": [31, 7]
            ])
            return
        }
        if let animation = animations[state] {
            image.append([
                "data": animation,
                "position": [imageX, 7]
            ])
        } else if style == .normal {
            // Centred in the 9 x 9 box the GIF would occupy.
            draw.append(["dfc": [imageX + 4, 11, 3, TC002Artwork.normalDotColor(for: state)]])
        }
    }

    private static func drawCommand(_ rect: TC002PixelRect) -> [String: Any] {
        ["df": [rect.x, rect.y, rect.width, rect.height, rect.color]]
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

}
