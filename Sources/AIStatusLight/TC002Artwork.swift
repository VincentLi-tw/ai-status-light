import Foundation

/// A deliberately small design system for TC002's 52 × 16 pixel canvas.
/// Keeping the artwork as rectangles means the clock preview and the payload
/// use exactly the same geometry.
struct TC002PixelRect: Identifiable, Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    let color: String

    var id: String { "\(x)-\(y)-\(width)-\(height)-\(color)" }
}

enum TC002Artwork {
    static let canvasWidth = 52
    static let canvasHeight = 16
    static let background = "#000000"
    static let divider = "#283536"

    /// `frame` counts the preview's ticks, see `frameInterval(style:)`.
    static func rectangles(
        chatGPT: ActivityState,
        claude: ActivityState,
        style: TC002AnimationStyle,
        frame: Int = 0
    ) -> [TC002PixelRect] {
        switch style {
        case .normal:
            return [rect(25, 0, 1, 16, "#202020")]
                + normalIndicator(for: chatGPT, x: 9, frame: frame)
                + normalIndicator(for: claude, x: 35, frame: frame)
        case .mascot:
            return mascotRectangles(chatGPT: chatGPT, claude: claude, frame: frame)
        }
    }

    static func frameInterval(style: TC002AnimationStyle) -> TimeInterval {
        style == .normal ? 0.1 : 0.34
    }

    private static func mascotRectangles(
        chatGPT: ActivityState,
        claude: ActivityState,
        frame: Int
    ) -> [TC002PixelRect] {
        [
            TC002PixelRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight, color: background),
            TC002PixelRect(x: 25, y: 1, width: 1, height: 14, color: divider)
        ]
        + gptMark(for: chatGPT)
        + claudeVisual(for: claude, frame: frame)
        + [
            statusPip(x: 22, state: chatGPT),
            statusPip(x: 48, state: claude)
        ]
    }

    /// The Claw mascot stands in for the idle/notRunning/inaccessible states.
    /// The other four states are represented on the real TC002 by a small
    /// looping status GIF instead (see `TC002PayloadBuilder.animations`); the
    /// pulsing diamond here is this preview's stand-in for that same GIF, so
    /// the mascot doesn't just vanish while previewing those states.
    private static func claudeVisual(for state: ActivityState, frame: Int) -> [TC002PixelRect] {
        switch state {
        case .generating, .needsAttention, .completed, .error:
            return statusIcon(for: state, frame: frame)
        default:
            return clawMascot(for: state, frame: frame)
        }
    }

    static func labels(style: TC002AnimationStyle) -> [(content: String, rect: [Int])] {
        switch style {
        case .normal: return [("GPT", [0, 0, 26, 6]), ("CLAUDE", [26, 0, 26, 6])]
        case .mascot: return [("GPT", [5, 0, 15, 5]), ("CLAW", [31, 0, 15, 5])]
        }
    }

    /// Fill colour of the normal style's status dot (states without a GIF).
    static func normalDotColor(for state: ActivityState) -> String {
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

    // Row widths of the shapes in the 9 x 9 indicator box.
    private static let dot = [0, 1, 5, 5, 7, 5, 5, 1, 0]
    private static let small = [0, 0, 3, 5, 5, 5, 3, 0, 0]
    private static let medium = [0, 3, 5, 7, 7, 7, 5, 3, 0]
    private static let large = [3, 7, 7, 9, 9, 9, 7, 7, 3]
    private static let blank: [Int] = []

    /// The frames of the status GIFs in `TC002PayloadBuilder`, with their
    /// delays rounded to preview ticks of 0.1 s.
    private static func gifFrames(for state: ActivityState) -> [(rows: [Int], color: String, ticks: Int)] {
        let color = normalDotColor(for: state)
        switch state {
        case .generating:
            return [(small, "#001A33", 2), (medium, "#004C99", 2), (large, color, 2), (medium, "#004C99", 2)]
        case .needsAttention:
            return [(large, color, 4), (blank, color, 3)]
        case .completed:
            return [(large, color, 2), (medium, "#008833", 2), (large, color, 5)]
        case .error:
            return [(large, color, 2), (blank, color, 2)]
        case .notRunning, .idle, .inaccessible:
            return [(dot, color, 1)]
        }
    }

    private static func normalIndicator(for state: ActivityState, x: Int, frame: Int) -> [TC002PixelRect] {
        let frames = gifFrames(for: state)
        var tick = frame % frames.reduce(0) { $0 + $1.ticks }
        let current = frames.first { candidate in
            if tick < candidate.ticks { return true }
            tick -= candidate.ticks
            return false
        } ?? frames[0]
        return centeredRows(current.rows, x: x, color: current.color)
    }

    private static func centeredRows(_ widths: [Int], x: Int, color: String) -> [TC002PixelRect] {
        widths.enumerated().compactMap { row, width in
            guard width > 0 else { return nil }
            return rect(x + (9 - width) / 2, 7 + row, width, 1, color)
        }
    }

    private static func gptMark(for state: ActivityState) -> [TC002PixelRect] {
        let (bright, shade) = gptColors(for: state)
        // Six chunky loops around a dark centre: a compact nod to the GPT knot.
        return [
            rect(11, 7, 4, 2, bright),
            rect(14, 8, 3, 3, shade),
            rect(14, 11, 2, 3, bright),
            rect(11, 13, 4, 2, shade),
            rect(9, 11, 3, 3, bright),
            rect(9, 8, 2, 3, shade)
        ]
    }

    private static func clawMascot(for state: ActivityState, frame: Int) -> [TC002PixelRect] {
        let (orange, shadow) = clawColors(for: state)
        let pose = frame % 3
        let blink = pose == 1
        let wavingArmY = pose == 1 ? 7 : (pose == 2 ? 11 : 9)

        var pixels: [TC002PixelRect] = [
            // Round ears, then a wide-cheeked head that tapers back into the body.
            // Rows are merged (overlapping in one colour) to stay within
            // TC002's 32 draw commands when all four usage bars are shown.
            rect(34, 7, 2, 1, orange), rect(42, 7, 2, 1, orange),
            rect(33, 8, 12, 4, orange),
            rect(32, 9, 14, 2, orange),
            rect(34, 12, 10, 1, orange),
            rect(33, 13, 12, 2, orange),
            rect(33, 15, 2, 1, shadow), rect(36, 15, 2, 1, shadow),
            rect(40, 15, 2, 1, shadow), rect(43, 15, 2, 1, shadow),
            rect(31, 12, 1, 3, orange),
            rect(46, wavingArmY, 2, 2, orange)
        ]

        if !blink {
            pixels.append(rect(34, 10, 2, 1, background))
            pixels.append(rect(42, 10, 2, 1, background))
        }

        return pixels
    }

    /// A small breathing diamond in the 9 × 9 box the real TC002 fills with
    /// its own status GIF for these four states.
    private static func statusIcon(for state: ActivityState, frame: Int) -> [TC002PixelRect] {
        let color = statusColor(for: state)
        let widths = frame % 2 == 0 ? [1, 3, 5, 7, 9, 7, 5, 3, 1] : [0, 1, 3, 5, 7, 5, 3, 1, 0]
        return centeredRows(widths, x: 35, color: color)
    }

    private static func statusPip(x: Int, state: ActivityState) -> TC002PixelRect {
        rect(x, 2, 2, 2, statusColor(for: state))
    }

    private static func gptColors(for state: ActivityState) -> (String, String) {
        switch state {
        case .notRunning: return ("#1C4A41", "#12332D")
        case .inaccessible: return ("#6E43A3", "#422462")
        default: return ("#10A37F", "#087B61")
        }
    }

    private static func clawColors(for state: ActivityState) -> (String, String) {
        switch state {
        case .notRunning: return ("#6B3B20", "#452515")
        case .inaccessible: return ("#8C5AB8", "#583872")
        default: return ("#E67E2E", "#B95120")
        }
    }

    static func statusColor(for state: ActivityState) -> String {
        switch state {
        case .notRunning: return "#263031"
        case .idle: return "#A7F3D0"
        case .generating: return "#49A7FF"
        case .needsAttention: return "#FFD166"
        case .completed: return "#52E091"
        case .error: return "#FF6262"
        case .inaccessible: return "#C084FC"
        }
    }

    private static func rect(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ color: String) -> TC002PixelRect {
        TC002PixelRect(x: x, y: y, width: width, height: height, color: color)
    }
}
