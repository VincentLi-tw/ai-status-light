// Spec: docs/test-specs/animation-style.md
//
// Isolation: settings use a throwaway UserDefaults suite stored in a temporary
// directory (never .standard), and no TC002 client or networking code is
// compiled into this binary.
import Foundation
import ImageIO

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
}

func unwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
}

/// Fails once, with the number of broken cases and the first few of them.
func requireNone(_ problems: [String], _ message: String, showing limit: Int = 3) throws {
    guard !problems.isEmpty else { return }
    let shown = problems.prefix(limit).map { "\n        " + $0 }.joined()
    throw Failure(description: "\(message): \(problems.count) case(s)\(shown)")
}

let projectDirectory = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : FileManager.default.currentDirectoryPath
)

// MARK: - State combinations

let states = ActivityState.allCases
let statePairs = states.flatMap { gpt in states.map { (gpt: gpt, claude: $0) } }
let staticStates: [ActivityState] = [.notRunning, .idle, .inaccessible]
let animatedStates: [ActivityState] = [.generating, .needsAttention, .completed, .error]
let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

struct Scenario {
    let gpt: ActivityState
    let claude: ActivityState
    let gptPercent: (Int, Int)?
    let claudePercent: (Int, Int)?
    var duration = 3_600

    var name: String {
        func text(_ p: (Int, Int)?) -> String { p.map { "\($0.0)%/\($0.1)%" } ?? "none" }
        return "gpt=\(gpt) claude=\(claude) usage gpt=\(text(gptPercent)) claude=\(text(claudePercent))"
    }

    var readings: [AppReading] {
        [
            AppReading(app: .chatGPT, state: gpt, processIdentifier: nil, observedAt: fixedDate),
            AppReading(app: .claude, state: claude, processIdentifier: nil, observedAt: fixedDate)
        ]
    }

    var chatGPTUsage: ChatGPTUsage? {
        gptPercent.map {
            ChatGPTUsage(fiveHour: window($0.0), weekly: window($0.1), fetchedAt: fixedDate)
        }
    }

    var claudeUsage: ClaudeUsage? {
        claudePercent.map {
            ClaudeUsage(fiveHour: window($0.0), weekly: window($0.1), fetchedAt: fixedDate)
        }
    }

    private func window(_ percent: Int) -> UsageWindow {
        UsageWindow(percentUsed: percent, resetsAt: fixedDate)
    }
}

/// 7 ChatGPT states x 7 Claude states x with/without each usage = 196.
/// Every bar is non-zero, which is the most expensive case.
let allScenarios: [Scenario] = statePairs.flatMap { pair in
    [false, true].flatMap { gptUsage in
        [false, true].map { claudeUsage in
            Scenario(
                gpt: pair.gpt, claude: pair.claude,
                gptPercent: gptUsage ? (92, 40) : nil,
                claudePercent: claudeUsage ? (75, 16) : nil
            )
        }
    }
}

/// Bar edge cases: empty, clamped, 1px minimum and both colour thresholds.
let sweepPercents = [-5, 0, 1, 11, 12, 50, 69, 70, 89, 90, 100, 150]
let sweepScenarios: [Scenario] = statePairs.flatMap { pair in
    sweepPercents.indices.map { index in
        let a = sweepPercents[index]
        let b = sweepPercents[(index + 5) % sweepPercents.count]
        return Scenario(gpt: pair.gpt, claude: pair.claude, gptPercent: (a, b), claudePercent: (b, a))
    }
}

// MARK: - Payloads

func decode(_ data: Data) throws -> [String: Any] {
    try unwrap(
        try JSONSerialization.jsonObject(with: data) as? [String: Any],
        "payload is not a JSON object"
    )
}

func payload(_ s: Scenario, style: TC002AnimationStyle) throws -> [String: Any] {
    try decode(TC002PayloadBuilder.makePayload(
        readings: s.readings, chatGPTUsage: s.chatGPTUsage,
        claudeUsage: s.claudeUsage, duration: s.duration, style: style
    ))
}

func legacyNormal(_ s: Scenario) throws -> [String: Any] {
    try decode(LegacyNormalPayloadBuilder.makePayload(
        readings: s.readings, chatGPTUsage: s.chatGPTUsage,
        claudeUsage: s.claudeUsage, duration: s.duration
    ))
}

func goldenMascot(_ s: Scenario) throws -> [String: Any] {
    try decode(GoldenMascotPayloadBuilder.makePayload(
        readings: s.readings, chatGPTUsage: s.chatGPTUsage,
        claudeUsage: s.claudeUsage, duration: s.duration
    ))
}

func drawCommands(_ payload: [String: Any]) throws -> [[String: Any]] {
    try unwrap(payload["draw"] as? [[String: Any]], "payload has no draw array")
}

func same(_ a: Any?, _ b: Any?) -> Bool {
    guard let a = a as? NSObject, let b = b as? NSObject else { return false }
    return a.isEqual(b)
}

// MARK: - Rasterizer

/// 52 x 16 canvas. Cells start "unpainted", so dropping a black rectangle is a
/// visible difference: the device's own clear colour is not assumed.
struct Canvas: Equatable {
    static let width = 52
    static let height = 16
    static let unpainted = "------"
    var cells = [String](repeating: unpainted, count: width * height)

    subscript(x: Int, y: Int) -> String { cells[y * Canvas.width + x] }

    /// The colour a viewer sees: unpainted pixels are dark.
    func seen(_ x: Int, _ y: Int) -> String { self[x, y] == Canvas.unpainted ? "#000000" : self[x, y] }

    mutating func paint(_ x: Int, _ y: Int, _ color: String) throws {
        try require(
            (0..<Canvas.width).contains(x) && (0..<Canvas.height).contains(y),
            "pixel (\(x),\(y)) is outside the canvas"
        )
        cells[y * Canvas.width + x] = color.uppercased()
    }

    mutating func fill(x: Int, y: Int, width: Int, height: Int, color: String) throws {
        try require(width > 0 && height > 0, "empty rectangle at (\(x),\(y))")
        for row in y..<(y + height) {
            for column in x..<(x + width) { try paint(column, row, color) }
        }
    }

    func firstDifference(from other: Canvas) -> String {
        guard let i = cells.indices.first(where: { cells[$0] != other.cells[$0] }) else { return "none" }
        return "(\(i % Canvas.width),\(i / Canvas.width)) is \(cells[i]), expected \(other.cells[i])"
    }
}

/// Supports df (filled rect), dl (horizontal or vertical line, both ends
/// included) and dfc (filled circle). Anything else fails loudly.
func rasterize(_ commands: [[String: Any]]) throws -> Canvas {
    var canvas = Canvas()
    for command in commands {
        try require(command.count == 1, "a draw command needs exactly one key: \(command)")
        let name = command.keys.first!
        let args = try unwrap(command[name] as? [Any], "bad arguments for \(name)")
        let color = try unwrap(args.last as? String, "\(name) has no colour")
        let n = args.dropLast().compactMap { $0 as? Int }
        try require(n.count == args.count - 1, "\(name) has non-integer arguments")
        switch (name, n.count) {
        case ("df", 4):
            try canvas.fill(x: n[0], y: n[1], width: n[2], height: n[3], color: color)
        case ("dl", 4):
            try require(n[0] == n[2] || n[1] == n[3], "diagonal dl is not supported")
            try canvas.fill(
                x: min(n[0], n[2]), y: min(n[1], n[3]),
                width: abs(n[2] - n[0]) + 1, height: abs(n[3] - n[1]) + 1, color: color
            )
        case ("dfc", 3):
            for dy in -n[2]...n[2] {
                for dx in -n[2]...n[2] where dx * dx + dy * dy <= n[2] * n[2] {
                    try canvas.paint(n[0] + dx, n[1] + dy, color)
                }
            }
        default:
            throw Failure(description: "unsupported draw command \(name) with \(n.count) numbers")
        }
    }
    return canvas
}

func preview(
    _ gpt: ActivityState, _ claude: ActivityState,
    style: TC002AnimationStyle, frame: Int
) throws -> Canvas {
    var canvas = Canvas()
    for r in TC002Artwork.rectangles(chatGPT: gpt, claude: claude, style: style, frame: frame) {
        try canvas.fill(x: r.x, y: r.y, width: r.width, height: r.height, color: r.color)
    }
    return canvas
}

// MARK: - Settings

func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("aisl-anim-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let suite = directory.appendingPathComponent("settings").path
    let defaults = try unwrap(UserDefaults(suiteName: suite), "cannot create test suite")
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    try body(defaults)
}

func testSettingsDefaultIsNormal() throws {
    try withDefaults { defaults in
        try require(TC002AnimationSettings(defaults: defaults).style == .normal, "default is not normal")
        try require(defaults.object(forKey: "tc002AnimationStyle") == nil, "reading wrote a value")
    }
}

func testSettingsPersist() throws {
    try require(TC002AnimationSettings.styleKey == "tc002AnimationStyle", "wrong key")
    try withDefaults { defaults in
        for style in [TC002AnimationStyle.mascot, .normal, .mascot] {
            TC002AnimationSettings(defaults: defaults).style = style
            try require(
                defaults.string(forKey: "tc002AnimationStyle") == style.rawValue,
                "\(style) was not stored as its raw value"
            )
            try require(
                TC002AnimationSettings(defaults: defaults).style == style,
                "\(style) was not read back"
            )
        }
    }
}

func testSettingsUnknownValuesAreNormal() throws {
    let values: [Any] = ["", "Mascot", "claw", " mascot", 1, true, Data("mascot".utf8), ["mascot"]]
    try withDefaults { defaults in
        for value in values {
            defaults.set(value, forKey: "tc002AnimationStyle")
            try require(
                TC002AnimationSettings(defaults: defaults).style == .normal,
                "stored \(value) did not fall back to normal"
            )
        }
    }
}

func testStyleCasesAndTitles() throws {
    // Updated for the meter/icon modes (docs/test-specs/display-modes.md).
    let cases = TC002AnimationStyle.allCases
    try require(cases.map(\.rawValue) == ["normal", "mascot", "meter", "icon"], "raw values")
    try require(cases.map(\.title) == ["普通", "吉祥物", "儀表", "圖示"], "titles")
}

// MARK: - Normal payload == d99cba0

func normalMismatches(_ scenarios: [Scenario]) throws -> [String] {
    try scenarios.compactMap { s in
        let actual = try payload(s, style: .normal)
        let expected = try legacyNormal(s)
        if same(actual, expected) { return nil }
        let keys = Set(actual.keys).union(expected.keys).sorted()
            .filter { !same(actual[$0], expected[$0]) }
        return "\(s.name): differs in \(keys.joined(separator: ", "))"
    }
}

func testNormalPayloadMatchesLegacyForAllCombinations() throws {
    try require(allScenarios.count == 196, "expected 196 combinations")
    try requireNone(try normalMismatches(allScenarios), "normal payload differs from d99cba0")
}

func testNormalPayloadMatchesLegacyUsageSweep() throws {
    try requireNone(try normalMismatches(sweepScenarios), "normal usage bars differ from d99cba0")
}

func testNormalIsTheDefaultStyle() throws {
    let problems: [String] = try allScenarios.compactMap { s in
        let actual = try decode(TC002PayloadBuilder.makePayload(
            readings: s.readings, chatGPTUsage: s.chatGPTUsage, claudeUsage: s.claudeUsage
        ))
        return same(actual, try legacyNormal(s)) ? nil : s.name
    }
    try requireNone(problems, "makePayload without style is not the normal style")
}

func testNormalPayloadDurationAndMissingReadings() throws {
    var scenario = Scenario(gpt: .idle, claude: .idle, gptPercent: nil, claudePercent: nil)
    scenario.duration = 7
    try requireNone(try normalMismatches([scenario]), "duration is not passed through")
    let empty = try decode(TC002PayloadBuilder.makePayload(readings: [], style: .normal))
    let expected = try decode(LegacyNormalPayloadBuilder.makePayload(readings: []))
    try require(same(empty, expected), "missing readings must render as notRunning")
}

// MARK: - Mascot payload == c03be41, pixel for pixel

func mascotMismatches(_ scenarios: [Scenario]) throws -> [String] {
    try scenarios.compactMap { s in
        let actual = try payload(s, style: .mascot)
        let expected = try goldenMascot(s)
        if Set(actual.keys) != Set(expected.keys) { return "\(s.name): top-level keys differ" }
        for key in expected.keys where key != "draw" && !same(actual[key], expected[key]) {
            return "\(s.name): \(key) differs"
        }
        let commands = try drawCommands(actual)
        // The device's circle shape is unknown, so dfc cannot prove equal pixels.
        if commands.contains(where: { $0["dfc"] != nil }) { return "\(s.name): uses dfc" }
        let canvas = try rasterize(commands)
        let golden = try rasterize(try drawCommands(expected))
        if canvas == golden { return nil }
        return "\(s.name): pixel \(canvas.firstDifference(from: golden))"
    }
}

func testMascotPayloadPixelsMatchGolden() throws {
    try requireNone(try mascotMismatches(allScenarios), "mascot output changed")
}

func testMascotPayloadUsageSweepPixelsMatchGolden() throws {
    try requireNone(try mascotMismatches(sweepScenarios), "mascot usage bars changed")
}

// MARK: - Limits

func overLimit(_ style: TC002AnimationStyle) throws -> [String] {
    try (allScenarios + sweepScenarios).compactMap { s in
        let count = try drawCommands(try payload(s, style: style)).count
        return count <= 32 ? nil : "\(count) draw commands: \(s.name)"
    }
}

func testNormalStaysWithinDrawLimit() throws {
    try requireNone(try overLimit(.normal), "normal exceeds 32 draw commands")
}

func testMascotStaysWithinDrawLimit() throws {
    let problems = try overLimit(.mascot)
    // List every state pair once, so the whole failing set is visible.
    var seen: [String] = []
    for line in problems {
        let key = line.components(separatedBy: " usage ")[0]
        if !seen.contains(where: { $0.hasPrefix(key) }) { seen.append(line) }
    }
    if !problems.isEmpty {
        throw Failure(description: "mascot exceeds 32 draw commands: \(problems.count) case(s), "
            + "\(seen.count) state pair(s)" + seen.map { "\n        " + $0 }.joined())
    }
}

func testImageCountWithinLimit() throws {
    let problems: [String] = try TC002AnimationStyle.allCases.flatMap { style in
        try allScenarios.compactMap { s in
            let images = try payload(s, style: style)["image"] as? [[String: Any]] ?? []
            return images.count <= 3 ? nil : "\(style) \(s.name)"
        }
    }
    try requireNone(problems, "more than three GIF elements")
}

// MARK: - Preview

func labelList(_ labels: [(content: String, rect: [Int])]) -> [String] {
    labels.map { "\($0.content) \($0.rect)" }
}

func testPreviewLabelsNormal() throws {
    try require(
        labelList(TC002Artwork.labels(style: .normal)) == ["GPT [0, 0, 26, 6]", "CLAUDE [26, 0, 26, 6]"],
        "got \(labelList(TC002Artwork.labels(style: .normal)))"
    )
}

func testPreviewLabelsMascot() throws {
    try require(
        labelList(TC002Artwork.labels(style: .mascot)) == ["GPT [5, 0, 15, 5]", "CLAW [31, 0, 15, 5]"],
        "got \(labelList(TC002Artwork.labels(style: .mascot)))"
    )
}

func testPreviewMascotPixelsMatchGolden() throws {
    var problems: [String] = []
    for pair in statePairs {
        for frame in 0..<6 {
            var golden = Canvas()
            for r in GoldenMascotArtwork.rectangles(
                chatGPT: pair.gpt, claude: pair.claude, mascotFrame: frame
            ) {
                try golden.fill(x: r.x, y: r.y, width: r.width, height: r.height, color: r.color)
            }
            let canvas = try preview(pair.gpt, pair.claude, style: .mascot, frame: frame)
            if canvas != golden {
                problems.append("\(pair) frame \(frame): pixel \(canvas.firstDifference(from: golden))")
            }
        }
    }
    try requireNone(problems, "mascot preview changed")
}

let previewFrames = 0..<24
/// Left edge of each half's 9 x 9 indicator box (rows 7...15).
let boxLeft: [AIApp: Int] = [.chatGPT: 9, .claude: 35]

func box(_ canvas: Canvas, _ app: AIApp) -> [String] {
    (7...15).map { y in (0..<9).map { canvas.seen(boxLeft[app]! + $0, y) }.joined(separator: " ") }
}

func testPreviewNormalDivider() throws {
    var problems: [String] = []
    for pair in statePairs {
        for frame in previewFrames {
            let canvas = try preview(pair.gpt, pair.claude, style: .normal, frame: frame)
            let ok = (0..<16).allSatisfy {
                canvas.seen(25, $0) == "#202020"
                    && canvas.seen(24, $0) != "#202020" && canvas.seen(26, $0) != "#202020"
            }
            if !ok { problems.append("\(pair) frame \(frame)") }
        }
    }
    try requireNone(problems, "divider must be x=25, y=0...15, #202020")
}

func testPreviewNormalStaticDots() throws {
    let colors: [ActivityState: String] = [
        .notRunning: "#101010", .idle: "#FFFFFF", .inaccessible: "#A000FF"
    ]
    var problems: [String] = []
    for state in staticStates {
        for frame in previewFrames {
            let canvas = try preview(state, state, style: .normal, frame: frame)
            for (app, centerX) in [(AIApp.chatGPT, 13), (.claude, 39)] {
                let color = colors[state]!
                func lit(_ dx: Int, _ dy: Int) -> Bool { canvas.seen(centerX + dx, 11 + dy) == color }
                var ok = [(0, 0), (-3, 0), (3, 0), (0, -3), (0, 3)].allSatisfy { lit($0.0, $0.1) }
                ok = ok && [(-3, -3), (3, -3), (-3, 3), (3, 3)].allSatisfy { !lit($0.0, $0.1) }
                // The whole half below the label: only the dot, symmetric, radius 3.
                let columns = app == .chatGPT ? 0..<25 : 26..<52
                for y in 6..<16 {
                    for x in columns where canvas.seen(x, y) != "#000000" {
                        let dx = x - centerX, dy = y - 11
                        ok = ok && abs(dx) <= 3 && abs(dy) <= 3 && lit(dx, dy)
                            && lit(-dx, dy) && lit(dx, -dy) && lit(dy, dx)
                    }
                }
                if !ok { problems.append("\(state) \(app) frame \(frame)") }
            }
        }
    }
    try requireNone(problems, "static dot differs from the payload's dfc")
}

/// The distinct 9 x 9 pictures of the status GIF the d99cba0 payload sends.
func gifPictures(_ state: ActivityState) throws -> Set<[String]> {
    let s = Scenario(gpt: state, claude: .idle, gptPercent: nil, claudePercent: nil)
    let images = try unwrap(try legacyNormal(s)["image"] as? [[String: Any]], "no image")
    let url = try unwrap(images.first?["data"] as? String, "no GIF for \(state)")
    let data = try unwrap(
        url.split(separator: ",").last.flatMap { Data(base64Encoded: String($0)) }, "bad base64"
    )
    let gif = try unwrap(CGImageSourceCreateWithData(data as CFData, nil), "bad GIF")
    var pictures: Set<[String]> = []
    for index in 0..<CGImageSourceGetCount(gif) {
        let image = try unwrap(CGImageSourceCreateImageAtIndex(gif, index, nil), "bad GIF frame")
        var bytes = [UInt8](repeating: 0, count: 9 * 9 * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try unwrap(CGContext(
                data: buffer.baseAddress, width: 9, height: 9, bitsPerComponent: 8, bytesPerRow: 36,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), "no bitmap context")
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 9))
        }
        pictures.insert((0..<9).map { y in
            (0..<9).map { x in
                let o = (y * 9 + x) * 4
                return String(format: "#%02X%02X%02X", bytes[o], bytes[o + 1], bytes[o + 2])
            }.joined(separator: " ")
        })
    }
    return pictures
}

func testPreviewNormalAnimationsFollowTheGIFs() throws {
    var problems: [String] = []
    for state in animatedStates {
        let expected = try gifPictures(state)
        try require(expected.count > 1, "test error: the \(state) GIF does not animate")
        for app in AIApp.allCases {
            // The other side stays static, so each side must animate on its own.
            let gpt: ActivityState = app == .chatGPT ? state : .idle
            let claude: ActivityState = app == .claude ? state : .idle
            let shown = Set(try previewFrames.map {
                box(try preview(gpt, claude, style: .normal, frame: $0), app)
            })
            if shown != expected {
                problems.append("\(state) \(app): \(shown.count) picture(s), "
                    + "\(shown.intersection(expected).count) of \(expected.count) GIF pictures matched")
            }
        }
    }
    try requireNone(problems, "preview does not reproduce the status GIF", showing: 8)
}

func testPreviewNormalHasNoMascot() throws {
    var problems: [String] = []
    for pair in statePairs {
        for frame in previewFrames {
            let canvas = try preview(pair.gpt, pair.claude, style: .normal, frame: frame)
            let stray = (0..<16).flatMap { y in (0..<52).map { (x: $0, y: y) } }.first { p in
                let inBox = p.y >= 7 && ((9..<18).contains(p.x) || (35..<44).contains(p.x))
                return canvas.seen(p.x, p.y) != "#000000" && p.x != 25 && !inBox
            }
            if let stray { problems.append("\(pair) frame \(frame): (\(stray.x),\(stray.y))") }
        }
    }
    try requireNone(problems, "normal preview draws outside the divider and indicator boxes")
}

// MARK: - Source checks

/// Source without `//` comments, so a comment cannot satisfy or break a check.
func source(_ relativePath: String) throws -> String {
    try String(contentsOf: projectDirectory.appendingPathComponent(relativePath), encoding: .utf8)
        .components(separatedBy: "\n")
        .map { line in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return "" }
            return line.range(of: " //").map { String(line[..<$0.lowerBound]) } ?? line
        }
        .joined(separator: "\n")
}

/// The `{ ... }` block that starts at the first brace after `marker`.
func block(after marker: String, in text: String) throws -> String {
    let start = try unwrap(text.range(of: marker), "'\(marker)' not found")
    let open = try unwrap(text[start.upperBound...].firstIndex(of: "{"), "no block after '\(marker)'")
    var depth = 0
    for index in text.indices[open...] {
        if text[index] == "{" { depth += 1 }
        if text[index] == "}" { depth -= 1 }
        if depth == 0 { return String(text[open...index]) }
    }
    throw Failure(description: "unbalanced block after '\(marker)'")
}

func matches(_ pattern: String, _ text: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
}

let monitorPath = "Sources/AIStatusLight/AppMonitor.swift"

func testWiringMonitorPublishesStyle() throws {
    let monitor = try source(monitorPath)
    try require(
        matches(#"@Published\s+var\s+tc002AnimationStyle\b"#, monitor),
        "no @Published var tc002AnimationStyle"
    )
    try require(
        matches(#"tc002AnimationStyle\s*=\s*TC002AnimationSettings\(defaults:\s*\.standard\)\.style"#, monitor),
        "initial value is not read from TC002AnimationSettings"
    )
}

func testWiringStyleChangeSavesAndResends() throws {
    let monitor = try source(monitorPath)
    let declaration = try block(after: "var tc002AnimationStyle", in: monitor)
    let didSet = try block(after: "didSet", in: declaration)
    try require(
        matches(#"TC002AnimationSettings\(defaults:\s*\.standard\)\.style\s*=\s*tc002AnimationStyle"#, didSet),
        "didSet does not save the style"
    )
    try require(
        didSet.contains("syncTC002Now()") || didSet.contains("publishToTC002("),
        "didSet does not resend to TC002"
    )
    let publish = try block(after: "private func publishToTC002", in: monitor)
    try require(publish.contains("guard tc002Enabled"), "resend is not limited to an enabled TC002")
}

func testWiringPublishUsesStyle() throws {
    let publish = try block(after: "private func publishToTC002", in: try source(monitorPath))
    try require(
        publish.contains("tc002AnimationStyle") && matches(#"makePayload\([^)]*\bstyle:"#, publish),
        "publishToTC002 does not pass the style to makePayload"
    )
}

func testWiringStylePicker() throws {
    let views = try source("Sources/AIStatusLight/DashboardView.swift")
        + source("Sources/AIStatusLight/TC002PreviewPanel.swift")
    try require(views.contains("$monitor.tc002AnimationStyle"), "no control bound to the style")
}

func testWiringPreviewPanelUsesStyle() throws {
    let panel = try source("Sources/AIStatusLight/TC002PreviewPanel.swift")
    try require(panel.contains("tc002AnimationStyle"), "panel does not read the style")
    try require(
        matches(#"TC002Artwork\.rectangles\([^)]*\bstyle:"#, panel),
        "panel does not pass the style to rectangles"
    )
    try require(panel.contains("TC002Artwork.labels(style:"), "panel does not use labels(style:)")
    try require(!panel.contains("previewLabel(\"CLAW\""), "panel still hard-codes the mascot label")
}

func testStatusCardsAndMenuBarIgnoreStyle() throws {
    let dashboard = try source("Sources/AIStatusLight/DashboardView.swift")
    let surfaces = [
        "StatusCard": try block(after: "struct StatusCard", in: dashboard),
        "AIStatusLightApp": try source("Sources/AIStatusLight/AIStatusLightApp.swift"),
        "Models": try source("Sources/AIStatusLight/Models.swift")
    ]
    for (name, text) in surfaces {
        for word in ["TC002Artwork", "AnimationStyle", "Mascot", "mascot"] {
            try require(!text.contains(word), "\(name) refers to \(word)")
        }
    }
}

// MARK: - Test harness

func testRasterizer() throws {
    let canvas = try rasterize([
        ["df": [0, 0, 2, 2, "#000000"]], ["dl": [3, 0, 3, 2, "#abcdef"]],
        ["dfc": [10, 8, 1, "#FFFFFF"]]
    ])
    let painted = canvas.cells.filter { $0 != Canvas.unpainted }.count
    try require(painted == 4 + 3 + 5, "painted \(painted) pixels")
    try require(canvas[1, 1] == "#000000" && canvas[3, 2] == "#ABCDEF", "wrong colours")
    try require(canvas != Canvas(), "black must differ from unpainted")
    for bad in [["dp": [0, 0, "#FFFFFF"]], ["df": [51, 0, 2, 1, "#FFFFFF"]]] as [[String: Any]] {
        try require((try? rasterize([bad])) == nil, "\(bad) must be rejected")
    }
}

let tests: [(String, () throws -> Void)] = [
    ("HR-01 testRasterizer", testRasterizer),
    ("SE-01 testSettingsDefaultIsNormal", testSettingsDefaultIsNormal),
    ("SE-02 testSettingsPersist", testSettingsPersist),
    ("SE-03 testSettingsUnknownValuesAreNormal", testSettingsUnknownValuesAreNormal),
    ("SE-04 testStyleCasesAndTitles", testStyleCasesAndTitles),
    ("NP-01 testNormalPayloadMatchesLegacyForAllCombinations", testNormalPayloadMatchesLegacyForAllCombinations),
    ("NP-02 testNormalPayloadMatchesLegacyUsageSweep", testNormalPayloadMatchesLegacyUsageSweep),
    ("NP-03 testNormalIsTheDefaultStyle", testNormalIsTheDefaultStyle),
    ("NP-04 testNormalPayloadDurationAndMissingReadings", testNormalPayloadDurationAndMissingReadings),
    ("MP-01 testMascotPayloadPixelsMatchGolden", testMascotPayloadPixelsMatchGolden),
    ("MP-02 testMascotPayloadUsageSweepPixelsMatchGolden", testMascotPayloadUsageSweepPixelsMatchGolden),
    ("LM-01 testNormalStaysWithinDrawLimit", testNormalStaysWithinDrawLimit),
    ("LM-02 testMascotStaysWithinDrawLimit", testMascotStaysWithinDrawLimit),
    ("LM-03 testImageCountWithinLimit", testImageCountWithinLimit),
    ("PV-01 testPreviewLabelsNormal", testPreviewLabelsNormal),
    ("PV-02 testPreviewLabelsMascot", testPreviewLabelsMascot),
    ("PV-03 testPreviewMascotPixelsMatchGolden", testPreviewMascotPixelsMatchGolden),
    ("PV-04 testPreviewNormalDivider", testPreviewNormalDivider),
    ("PV-05 testPreviewNormalStaticDots", testPreviewNormalStaticDots),
    ("PV-06 testPreviewNormalAnimationsFollowTheGIFs", testPreviewNormalAnimationsFollowTheGIFs),
    ("PV-07 testPreviewNormalHasNoMascot", testPreviewNormalHasNoMascot),
    ("WR-01 testWiringMonitorPublishesStyle", testWiringMonitorPublishesStyle),
    ("WR-02 testWiringStyleChangeSavesAndResends", testWiringStyleChangeSavesAndResends),
    ("WR-03 testWiringPublishUsesStyle", testWiringPublishUsesStyle),
    ("WR-04 testWiringStylePicker", testWiringStylePicker),
    ("WR-05 testWiringPreviewPanelUsesStyle", testWiringPreviewPanelUsesStyle),
    ("UI-01 testStatusCardsAndMenuBarIgnoreStyle", testStatusCardsAndMenuBarIgnoreStyle)
]

var failures = 0
for (name, test) in tests {
    do {
        try test()
        print("  PASS  \(name)")
    } catch {
        failures += 1
        print("  FAIL  \(name): \(error)")
    }
}
print("TC002 animation style verification: \(tests.count) tests, \(failures) failed")
exit(failures == 0 ? 0 : 1)
