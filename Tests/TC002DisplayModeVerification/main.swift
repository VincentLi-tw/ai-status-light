// Spec: docs/test-specs/display-modes.md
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

let states = ActivityState.allCases
let statePairs = states.flatMap { gpt in states.map { (gpt: gpt, claude: $0) } }
let newStyles: [TC002AnimationStyle] = [.meter, .icon]
let oldStyles: [TC002AnimationStyle] = [.normal, .mascot]
// Explicit, so a wrong `allCases` cannot shrink what is checked.
let everyStyle: [TC002AnimationStyle] = [.normal, .mascot, .meter, .icon]
let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: - Scenarios

struct Scenario {
    let gpt: ActivityState
    let claude: ActivityState
    var gptPercent: (Int, Int)?
    var claudePercent: (Int, Int)?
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
        gptPercent.map { ChatGPTUsage(fiveHour: window($0.0), weekly: window($0.1), fetchedAt: fixedDate) }
    }

    var claudeUsage: ClaudeUsage? {
        claudePercent.map { ClaudeUsage(fiveHour: window($0.0), weekly: window($0.1), fetchedAt: fixedDate) }
    }

    private func window(_ percent: Int) -> UsageWindow {
        UsageWindow(percentUsed: percent, resetsAt: fixedDate)
    }
}

/// percentUsed is an Int, so 69.9, 89.9 and NaN cannot be constructed.
let sweepPercents = [Int.min, -1, 0, 1, 3, 4, 11, 12, 50, 69, 70, 89, 90, 99, 100, 101, Int.max]

/// 49 state pairs x with/without each service's usage.
let presenceScenarios: [Scenario] = statePairs.flatMap { pair in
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
let sweepScenarios: [Scenario] = statePairs.flatMap { pair in
    sweepPercents.indices.map { index in
        let a = sweepPercents[index]
        let b = sweepPercents[(index + 7) % sweepPercents.count]
        return Scenario(gpt: pair.gpt, claude: pair.claude, gptPercent: (a, b), claudePercent: (b, a))
    }
}

// MARK: - Payloads

func decode(_ data: Data) throws -> [String: Any] {
    try unwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], "payload is not a JSON object")
}

func payloadData(_ s: Scenario, style: TC002AnimationStyle) throws -> Data {
    try TC002PayloadBuilder.makePayload(
        readings: s.readings, chatGPTUsage: s.chatGPTUsage,
        claudeUsage: s.claudeUsage, duration: s.duration, style: style
    )
}

func payload(_ s: Scenario, style: TC002AnimationStyle) throws -> [String: Any] {
    try decode(payloadData(s, style: style))
}

func drawCommands(_ payload: [String: Any]) throws -> [[String: Any]] {
    try unwrap(payload["draw"] as? [[String: Any]], "payload has no draw array")
}

func images(_ payload: [String: Any]) throws -> [[String: Any]] {
    try unwrap(payload["image"] as? [[String: Any]], "payload has no image array")
}

func gifData(_ url: String) throws -> Data {
    let prefix = "data:image/gif;base64,"
    try require(url.hasPrefix(prefix), "image data is not a GIF data URL")
    return try unwrap(Data(base64Encoded: String(url.dropFirst(prefix.count))), "bad base64")
}

var gifCache: [String: DecodedGIF] = [:]

/// The decoded GIF the payload places at `position`.
func gif(_ payload: [String: Any], at position: [Int]) throws -> DecodedGIF {
    let found = try images(payload).filter { ($0["position"] as? [Int]) == position }
    try require(found.count == 1, "\(found.count) images at \(position), expected 1")
    let url = try unwrap(found[0]["data"] as? String, "image has no data")
    if let cached = gifCache[url] { return cached }
    let decoded = try DecodedGIF(try gifData(url))
    gifCache[url] = decoded
    return decoded
}

// MARK: - Canvas

struct Canvas: Equatable {
    static let width = 52
    static let height = 16
    var cells = [String](repeating: "#000000", count: width * height)

    subscript(x: Int, y: Int) -> String { cells[y * Canvas.width + x] }

    mutating func fill(x: Int, y: Int, width: Int, height: Int, color: String) throws {
        try require(
            width > 0 && height > 0 && x >= 0 && y >= 0
                && x + width <= Canvas.width && y + height <= Canvas.height,
            "rectangle [\(x),\(y),\(width),\(height)] is empty or outside the canvas"
        )
        for row in y..<(y + height) {
            for column in x..<(x + width) { cells[row * Canvas.width + column] = color.uppercased() }
        }
    }

    func firstDifference(from expected: Canvas) -> String {
        guard let i = cells.indices.first(where: { cells[$0] != expected.cells[$0] }) else { return "none" }
        return "(\(i % Canvas.width),\(i / Canvas.width)) is \(cells[i]), expected \(expected.cells[i])"
    }
}

/// Only df and straight dl: the new styles must not rely on the device's circle.
func rasterize(_ commands: [[String: Any]]) throws -> Canvas {
    var canvas = Canvas()
    for command in commands {
        try require(command.count == 1, "a draw command needs exactly one key: \(command)")
        let name = command.keys.first!
        let args = try unwrap(command[name] as? [Any], "bad arguments for \(name)")
        let color = try unwrap(args.last as? String, "\(name) has no colour")
        let n = args.dropLast().compactMap { $0 as? Int }
        try require(n.count == 4 && args.count == 5, "\(name) needs four integers")
        switch name {
        case "df":
            try canvas.fill(x: n[0], y: n[1], width: n[2], height: n[3], color: color)
        case "dl":
            try require(n[0] == n[2] || n[1] == n[3], "diagonal dl is not supported")
            try canvas.fill(
                x: min(n[0], n[2]), y: min(n[1], n[3]),
                width: abs(n[2] - n[0]) + 1, height: abs(n[3] - n[1]) + 1, color: color
            )
        default:
            throw Failure(description: "unsupported draw command \(name)")
        }
    }
    return canvas
}

// MARK: - The contract's artwork

struct Picture {
    let pixels: [String]
    let milliseconds: Int
}

let black = "#000000"
let trackColor = "#202020"

/// `#` is `color`, `.` is black.
func art(_ rows: [String], _ color: String) -> [String] {
    rows.flatMap { row in row.map { $0 == "#" ? color : black } }
}

let lampShape = [
    "..###..", ".#####.", "#######", "#######", "#######", ".#####.", "..###.."
]

func lampPictures(_ state: ActivityState) -> [Picture] {
    func lamp(_ color: String, _ ms: Int) -> Picture { Picture(pixels: art(lampShape, color), milliseconds: ms) }
    switch state {
    case .notRunning: return [lamp("#202020", 0)]
    case .idle: return [lamp("#A7F3D0", 0)]
    case .inaccessible: return [lamp("#A000FF", 0)]
    case .generating:
        return ["#002A55", "#0055AA", "#0080FF", "#0055AA"].map { lamp($0, 200) }
    case .needsAttention: return [lamp("#FFB000", 400), lamp(black, 300)]
    case .completed: return [lamp("#00FF66", 500), lamp("#008833", 200)]
    case .error: return [lamp("#FF2020", 200), lamp(black, 200)]
    }
}

let notRunningShape = [
    ".........", ".........", ".........", ".........", "..#####..",
    ".........", ".........", ".........", "........."
]
let ringShape = [
    ".........", "...###...", "..#...#..", ".#.....#.", ".#.....#.",
    ".#.....#.", "..#...#..", "...###...", "........."
]
let exclamationShape = [
    "...###...", "...###...", "...###...", "...###...", "...###...",
    "...###...", ".........", "...###...", "...###..."
]
let checkShape = [
    ".........", "........#", ".......##", "......##.", "#....##..",
    "##..##...", ".####....", "..##.....", "........."
]
let crossShape = [
    ".........", "##.....##", ".##...##.", "..##.##..", "...###...",
    "..##.##..", ".##...##.", "##.....##", "........."
]
let questionShape = [
    "..#####..", ".##...##.", "......##.", ".....##..", "....##...",
    "....##...", ".........", "....##...", "....##..."
]

/// Clockwise from the top right, around the centre (4,4).
let quadrants: [(name: String, contains: (Int, Int) -> Bool)] = [
    ("top right", { x, y in x >= 4 && y < 4 }),
    ("bottom right", { x, y in x > 4 && y >= 4 }),
    ("bottom left", { x, y in x <= 4 && y > 4 }),
    ("top left", { x, y in x < 4 && y <= 4 })
]

func spinner(_ quadrant: Int) -> [String] {
    ringShape.enumerated().flatMap { y, row in
        row.enumerated().map { x, mark in
            guard mark == "#" else { return black }
            return quadrants[quadrant].contains(x, y) ? "#0080FF" : "#003066"
        }
    }
}

func iconPictures(_ state: ActivityState) -> [Picture] {
    func one(_ rows: [String], _ color: String, _ ms: Int = 0) -> Picture {
        Picture(pixels: art(rows, color), milliseconds: ms)
    }
    switch state {
    case .notRunning: return [one(notRunningShape, "#404040")]
    case .idle: return [one(ringShape, "#A7F3D0")]
    case .inaccessible: return [one(questionShape, "#A000FF")]
    case .generating: return (0..<4).map { Picture(pixels: spinner($0), milliseconds: 150) }
    case .needsAttention: return [one(exclamationShape, "#FFB000", 400), one(exclamationShape, "#553A00", 300)]
    case .completed:
        // First only the short left stroke (x <= 3), then the whole tick.
        let stroke = checkShape.map { String($0.enumerated().map { $0.offset <= 3 ? $0.element : "." }) }
        return [one(stroke, "#00FF66", 150), one(checkShape, "#00FF66", 850)]
    case .error: return [one(crossShape, "#FF2020", 400), one(crossShape, "#550A0A", 300)]
    }
}

struct Layout {
    let style: TC002AnimationStyle
    let size: (width: Int, height: Int)
    let positions: (gpt: [Int], claude: [Int])
    let divider: [Any]
    let labels: [(content: String, rect: [Int])]
    let pictures: (ActivityState) -> [Picture]
}

let meterLayout = Layout(
    style: .meter, size: (7, 7), positions: ([14, 0], [14, 9]),
    divider: [0, 7, 51, 7, "#202020"],
    labels: [("GPT", [0, 1, 13, 5]), ("CLD", [0, 10, 13, 5])],
    pictures: lampPictures
)
let iconLayout = Layout(
    style: .icon, size: (9, 9), positions: ([9, 7], [35, 7]),
    divider: [25, 0, 25, 15, "#202020"],
    labels: [("GPT", [0, 0, 26, 6]), ("CLAUDE", [26, 0, 26, 6])],
    pictures: iconPictures
)

/// The picture on screen at preview tick `frame`: the one the looping GIF shows
/// `frame` x 100 ms after it started.
func sample(_ pictures: [Picture], frame: Int) -> Picture {
    let total = pictures.reduce(0) { $0 + $1.milliseconds }
    guard total > 0 else { return pictures[0] }
    var time = (frame % (total * 100)) * 100 % total
    for picture in pictures {
        if time < picture.milliseconds { return picture }
        time -= picture.milliseconds
    }
    return pictures[0]
}

// MARK: - Expected screens

func filled(_ length: Int, _ percent: Int) -> Int {
    let clamped = max(0, min(100, percent))
    return clamped > 0 ? max(1, length * clamped / 100) : 0
}

func barColor(_ percent: Int) -> String {
    let clamped = max(0, min(100, percent))
    return clamped < 70 ? "#1D9E75" : (clamped < 90 ? "#EF9F27" : "#E24B4A")
}

/// Divider and usage bars: everything that is not a GIF.
func expectedDrawing(_ layout: Layout, _ s: Scenario) throws -> Canvas {
    var canvas = Canvas()
    if layout.style == .meter {
        try canvas.fill(x: 0, y: 7, width: 52, height: 1, color: trackColor)
        for (usage, top) in [(s.gptPercent, 0), (s.claudePercent, 9)] {
            guard let usage else { continue }
            for (percent, y, height) in [(usage.0, top + 1, 3), (usage.1, top + 5, 1)] {
                try canvas.fill(x: 22, y: y, width: 30, height: height, color: trackColor)
                let width = filled(30, percent)
                if width > 0 {
                    try canvas.fill(x: 22, y: y, width: width, height: height, color: barColor(percent))
                }
            }
        }
    } else {
        try canvas.fill(x: 25, y: 0, width: 1, height: 16, color: trackColor)
        for (usage, left) in [(s.gptPercent, 0), (s.claudePercent, 47)] {
            guard let usage else { continue }
            for (percent, x) in [(usage.0, left), (usage.1, left + 3)] {
                try canvas.fill(x: x, y: 7, width: 2, height: 9, color: trackColor)
                let height = filled(9, percent)
                if height > 0 {
                    try canvas.fill(x: x, y: 16 - height, width: 2, height: height, color: barColor(percent))
                }
            }
        }
    }
    return canvas
}

func overlay(_ canvas: inout Canvas, _ pixels: [String], at position: [Int], width: Int) throws {
    for (index, color) in pixels.enumerated() {
        try canvas.fill(
            x: position[0] + index % width, y: position[1] + index / width,
            width: 1, height: 1, color: color
        )
    }
}

func expectedScreen(_ layout: Layout, _ s: Scenario, frame: Int) throws -> Canvas {
    var canvas = try expectedDrawing(layout, s)
    for (state, position) in [(s.gpt, layout.positions.gpt), (s.claude, layout.positions.claude)] {
        let picture = sample(layout.pictures(state), frame: frame)
        try overlay(&canvas, picture.pixels, at: position, width: layout.size.width)
    }
    return canvas
}

func previewRects(_ s: Scenario, style: TC002AnimationStyle, frame: Int) -> [TC002PixelRect] {
    TC002Artwork.rectangles(
        chatGPT: s.gpt, claude: s.claude, style: style, frame: frame,
        chatGPTUsage: s.chatGPTUsage, claudeUsage: s.claudeUsage
    )
}

func preview(_ s: Scenario, style: TC002AnimationStyle, frame: Int) throws -> Canvas {
    var canvas = Canvas()
    for r in previewRects(s, style: style, frame: frame) {
        try canvas.fill(x: r.x, y: r.y, width: r.width, height: r.height, color: r.color)
    }
    return canvas
}

// MARK: - Test tool checks

func imageIOFrames(_ data: Data) throws -> [(pixels: [String], delayCentiseconds: Int)] {
    let source = try unwrap(CGImageSourceCreateWithData(data as CFData, nil), "ImageIO cannot read GIF")
    return try (0..<CGImageSourceGetCount(source)).map { index in
        let image = try unwrap(CGImageSourceCreateImageAtIndex(source, index, nil), "bad frame")
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try unwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), "no bitmap context")
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let info = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = info?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
        let pixels = (0..<(width * height)).map {
            String(format: "#%02X%02X%02X", bytes[$0 * 4], bytes[$0 * 4 + 1], bytes[$0 * 4 + 2])
        }
        return (pixels, Int((delay * 100).rounded()))
    }
}

func compareWithImageIO(_ data: Data, _ name: String) throws {
    let mine = try DecodedGIF(data)
    let reference = try imageIOFrames(data)
    try require(mine.frames.count == reference.count, "\(name): frame count")
    for (index, frame) in mine.frames.enumerated() {
        try require(frame.pixels == reference[index].pixels.map(Optional.init), "\(name) frame \(index): pixels")
        try require(frame.delayCentiseconds == reference[index].delayCentiseconds, "\(name) frame \(index): delay")
    }
}

/// The GIFs origin/main already sends, made by another encoder.
func testDecoderMatchesImageIOOnExistingGIFs() throws {
    var urls: Set<String> = []
    for state in states {
        for style in [GoldenMainStyle.normal, .mascot] {
            let data = try GoldenMainPayloadBuilder.makePayload(
                readings: Scenario(gpt: state, claude: state).readings, style: style
            )
            for image in try images(try decode(data)) {
                urls.insert(try unwrap(image["data"] as? String, "no data"))
            }
        }
    }
    try require(urls.count == 5, "expected the 5 existing GIFs, got \(urls.count)")
    for url in urls { try compareWithImageIO(try gifData(url), "existing GIF") }
}

/// Large noisy frames force code widths up to 12 bits and table resets.
func testDecoderMatchesImageIOOnLargeGIF() throws {
    let side = 96
    var seed: UInt32 = 12_345
    var bytes: [UInt8] = []
    for _ in 0..<(side * side) {
        seed = seed &* 1_103_515_245 &+ 12_345
        let gray = UInt8(truncatingIfNeeded: (seed >> 16) % 64 * 4)
        bytes += [gray, gray, gray, 255]
    }
    let space = CGColorSpaceCreateDeviceRGB()
    let image = try unwrap(CGImage(
        width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
        space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent
    ), "cannot build test image")
    let data = NSMutableData()
    let destination = try unwrap(
        CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, 1, nil), "no GIF writer"
    )
    CGImageDestinationAddImage(destination, image, nil)
    try require(CGImageDestinationFinalize(destination), "cannot write GIF")
    try compareWithImageIO(data as Data, "large GIF")
}

func testDecoderRejectsBrokenGIFs() throws {
    let data = try GoldenMainPayloadBuilder.makePayload(
        readings: Scenario(gpt: .error, claude: .error).readings
    )
    let url = try unwrap(try images(try decode(data)).first?["data"] as? String, "no GIF")
    let good = try gifData(url)
    _ = try DecodedGIF(good)
    var header = good
    header[0] = 0x58
    for (name, bad) in [
        ("no trailer", Data(good.dropLast())), ("extra byte", good + Data([0])),
        ("header", header), ("truncated", Data(good.prefix(good.count / 2)))
    ] {
        try require((try? DecodedGIF(bad)) == nil, "\(name) must be rejected")
    }
}

func testContractArtworkIsConsistent() throws {
    for (state, rows) in [
        "notRunning": notRunningShape, "ring": ringShape, "!": exclamationShape,
        "check": checkShape, "cross": crossShape, "?": questionShape
    ] {
        try require(rows.count == 9 && rows.allSatisfy { $0.count == 9 }, "\(state) is not 9 x 9")
    }
    try require(lampShape.count == 7 && lampShape.allSatisfy { $0.count == 7 }, "lamp is not 7 x 7")
    let all = (0..<9).flatMap { y in (0..<9).map { x in (x, y) } }
    for (x, y) in all {
        let owners = quadrants.filter { $0.contains(x, y) }.count
        try require(owners == (x == 4 && y == 4 ? 0 : 1), "(\(x),\(y)) is in \(owners) quadrants")
    }
    let ring = all.filter { Array(ringShape[$0.1])[$0.0] == "#" }
    try require(ring.count == 16 && !ring.contains { $0 == (4, 4) }, "ring")
    for quadrant in quadrants {
        try require(ring.filter { quadrant.contains($0.0, $0.1) }.count == 4, "\(quadrant.name) is not 4 pixels")
    }
}

// MARK: - Settings

func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("aisl-display-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let suite = directory.appendingPathComponent("settings").path
    let defaults = try unwrap(UserDefaults(suiteName: suite), "cannot create test suite")
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    try body(defaults)
}

func testStyleCasesRawValuesAndTitles() throws {
    let cases = TC002AnimationStyle.allCases
    try require(cases == everyStyle, "cases are \(cases)")
    try require(cases.map(\.rawValue) == ["normal", "mascot", "meter", "icon"], "raw values")
    try require(cases.map(\.title) == ["普通", "吉祥物", "儀表", "圖示"], "titles are \(cases.map(\.title))")
}

func testSettingsDefaultAndUnknownValues() throws {
    try withDefaults { defaults in
        try require(TC002AnimationSettings(defaults: defaults).style == .normal, "default is not normal")
        try require(defaults.object(forKey: "tc002AnimationStyle") == nil, "reading wrote a value")
        for value in ["", "Meter", "ICON", "meter ", "gauge", "儀表", 2, Data("icon".utf8)] as [Any] {
            defaults.set(value, forKey: "tc002AnimationStyle")
            try require(
                TC002AnimationSettings(defaults: defaults).style == .normal,
                "stored \(value) did not fall back to normal"
            )
        }
    }
}

func testSettingsPersistNewStyles() throws {
    try withDefaults { defaults in
        for style in [TC002AnimationStyle.meter, .icon, .normal, .icon, .meter] {
            TC002AnimationSettings(defaults: defaults).style = style
            try require(defaults.string(forKey: "tc002AnimationStyle") == style.rawValue, "\(style) not stored")
            try require(TC002AnimationSettings(defaults: defaults).style == style, "\(style) not read back")
        }
    }
}

func testFrameIntervalOfNewStyles() throws {
    for style in newStyles {
        try require(
            TC002Artwork.frameInterval(style: style) == 0.1,
            "\(style) is \(TC002Artwork.frameInterval(style: style))"
        )
    }
}

// MARK: - normal and mascot == origin/main

func goldenStyle(_ style: TC002AnimationStyle) throws -> GoldenMainStyle {
    try unwrap(GoldenMainStyle(rawValue: style.rawValue), "no golden for \(style)")
}

func payloadMismatches(_ scenarios: [Scenario]) throws -> [String] {
    var problems: [String] = []
    for style in oldStyles {
        let golden = try goldenStyle(style)
        for s in scenarios {
            let expected = try GoldenMainPayloadBuilder.makePayload(
                readings: s.readings, chatGPTUsage: s.chatGPTUsage,
                claudeUsage: s.claudeUsage, duration: s.duration, style: golden
            )
            if try payloadData(s, style: style) != expected { problems.append("\(style) \(s.name)") }
        }
    }
    return problems
}

func testOldPayloadBytesMatchMain() throws {
    var short = Scenario(gpt: .idle, claude: .idle)
    short.duration = 7
    try requireNone(try payloadMismatches(presenceScenarios + [short]), "payload differs from origin/main")
    let unstyled = try TC002PayloadBuilder.makePayload(readings: [])
    try require(try unstyled == GoldenMainPayloadBuilder.makePayload(readings: []), "default style or missing readings")
}

func testOldPayloadUsageSweepMatchesMain() throws {
    try requireNone(try payloadMismatches(sweepScenarios), "usage bars differ from origin/main")
}

func testOldRectanglesMatchMainAndIgnoreUsage() throws {
    let usages: [((Int, Int)?, (Int, Int)?)] = [
        (nil, nil), ((0, 100), nil), (nil, (1, 90)), ((Int.max, -1), (70, 69))
    ]
    var problems: [String] = []
    for style in oldStyles {
        let golden = try goldenStyle(style)
        for pair in statePairs {
            for frame in Array(0..<30) + [8_000_000_001] {
                let expected = GoldenMainArtwork.rectangles(
                    chatGPT: pair.gpt, claude: pair.claude, style: golden, frame: frame
                ).map { "\($0.x),\($0.y),\($0.width),\($0.height),\($0.color)" }
                for usage in usages {
                    let s = Scenario(
                        gpt: pair.gpt, claude: pair.claude, gptPercent: usage.0, claudePercent: usage.1
                    )
                    let actual = previewRects(s, style: style, frame: frame)
                        .map { "\($0.x),\($0.y),\($0.width),\($0.height),\($0.color)" }
                    if actual != expected { problems.append("\(style) \(s.name) frame \(frame)") }
                }
            }
        }
    }
    try requireNone(problems, "rectangles differ from origin/main")
}

func labelList(_ labels: [(content: String, rect: [Int])]) -> [String] {
    labels.map { "\($0.content) \($0.rect)" }
}

func testOldLabelsAndIntervalsMatchMain() throws {
    for style in oldStyles {
        let golden = try goldenStyle(style)
        try require(
            labelList(TC002Artwork.labels(style: style)) == labelList(GoldenMainArtwork.labels(style: golden)),
            "\(style) labels"
        )
        try require(
            TC002Artwork.frameInterval(style: style) == GoldenMainArtwork.frameInterval(style: golden),
            "\(style) interval"
        )
    }
}

// MARK: - Limits

func testDrawAndImageLimitsForEveryStyle() throws {
    var problems: [String] = []
    for style in everyStyle {
        for s in presenceScenarios + sweepScenarios {
            let result = try payload(s, style: style)
            let draw = try drawCommands(result).count
            let image = try images(result).count
            if draw > 32 || image > 3 { problems.append("\(style) draw \(draw) image \(image): \(s.name)") }
        }
    }
    try requireNone(problems, "over TC002's limits")
}

// MARK: - meter / icon payload

func checkTextAndDivider(_ layout: Layout) throws {
    var scenario = Scenario(gpt: .idle, claude: .error, gptPercent: (50, 50), claudePercent: nil)
    scenario.duration = 7
    let result = try payload(scenario, style: layout.style)
    try require(Set(result.keys) == ["duration", "text", "image", "draw"], "keys are \(result.keys.sorted())")
    try require(result["duration"] as? Int == 7, "duration")
    let expectedText: [[String: Any]] = layout.labels.map {
        [
            "content": $0.content, "fontHeight": 5, "align": "center", "valign": "top",
            "rect": $0.rect, "color": "#FFFFFF"
        ]
    }
    let text = try unwrap(result["text"] as? [[String: Any]], "no text")
    try require((text as NSArray).isEqual(expectedText as NSArray), "text is \(text)")
    let divider = ["dl": layout.divider] as NSDictionary
    try require(
        try drawCommands(result).contains { divider.isEqual($0 as NSDictionary) },
        "missing divider dl \(layout.divider)"
    )
}

func checkImages(_ layout: Layout) throws {
    var problems: [String] = []
    for pair in statePairs {
        let result = try payload(Scenario(gpt: pair.gpt, claude: pair.claude), style: layout.style)
        let list = try images(result)
        let positions = list.compactMap { $0["position"] as? [Int] }
        if list.count != 2 || Set(positions) != [layout.positions.gpt, layout.positions.claude]
            || !list.allSatisfy({ Set($0.keys) == ["data", "position"] }) {
            problems.append("\(pair): positions \(positions)")
        }
    }
    try requireNone(problems, "expected one GIF per side")
}

/// Each side's state is checked with the other side on a different state.
func forEachGIF(_ layout: Layout, _ body: (ActivityState, DecodedGIF, Data) throws -> String?) throws {
    var problems: [String] = []
    for (index, state) in states.enumerated() {
        let other = states[(index + 1) % states.count]
        for app in AIApp.allCases {
            let s = app == .chatGPT
                ? Scenario(gpt: state, claude: other) : Scenario(gpt: other, claude: state)
            do {
                let position = app == .chatGPT ? layout.positions.gpt : layout.positions.claude
                let result = try payload(s, style: layout.style)
                let decoded = try gif(result, at: position)
                let url = try unwrap(
                    try images(result).first { ($0["position"] as? [Int]) == position }?["data"] as? String,
                    "no data"
                )
                if let problem = try body(state, decoded, try gifData(url)) {
                    problems.append("\(state) \(app): \(problem)")
                }
            } catch {
                problems.append("\(state) \(app): \(error)")
            }
        }
    }
    try requireNone(problems, "\(layout.style) GIFs")
}

func checkGIFFormat(_ layout: Layout) throws {
    try forEachGIF(layout) { state, decoded, data in
        let expected = layout.pictures(state)
        if decoded.version != "GIF89a" { return "version \(decoded.version)" }
        if data.last != 0x3B { return "no trailer" }
        if (decoded.width, decoded.height) != layout.size { return "size \(decoded.width)x\(decoded.height)" }
        if decoded.frames.count != expected.count {
            return "\(decoded.frames.count) frames, expected \(expected.count)"
        }
        guard expected.count > 1 else { return nil }
        if decoded.loopCount != 0 { return "loop count \(String(describing: decoded.loopCount)), expected 0" }
        let delays = decoded.frames.map(\.delayCentiseconds)
        let wanted = expected.map { $0.milliseconds / 10 }
        return delays == wanted ? nil : "delays \(delays) cs, expected \(wanted)"
    }
}

func checkGIFPixels(_ layout: Layout) throws {
    try forEachGIF(layout) { state, decoded, _ in
        let expected = layout.pictures(state)
        if decoded.frames.count != expected.count {
            return "\(decoded.frames.count) frames, expected \(expected.count)"
        }
        for (index, frame) in decoded.frames.enumerated() where frame.pixels != expected[index].pixels.map(Optional.init) {
            let at = frame.pixels.indices.first { frame.pixels[$0] != expected[index].pixels[$0] } ?? 0
            return "frame \(index) pixel (\(at % layout.size.width),\(at / layout.size.width)) is "
                + "\(frame.pixels[at] ?? "transparent"), expected \(expected[index].pixels[at])"
        }
        return nil
    }
}

func checkDrawing(_ layout: Layout, _ scenarios: [Scenario]) throws {
    let problems: [String] = scenarios.compactMap { s in
        do {
            let canvas = try rasterize(try drawCommands(try payload(s, style: layout.style)))
            let expected = try expectedDrawing(layout, s)
            return canvas == expected ? nil : "\(s.name): pixel \(canvas.firstDifference(from: expected))"
        } catch {
            return "\(s.name): \(error)"
        }
    }
    try requireNone(problems, "\(layout.style) divider/usage bars")
}

/// Missing data for one service draws nothing for it; missing readings are notRunning.
func checkMissingData(_ layout: Layout) throws {
    try checkDrawing(layout, presenceScenarios)
    let empty = try decode(TC002PayloadBuilder.makePayload(readings: [], style: layout.style))
    let explicit = try payload(Scenario(gpt: .notRunning, claude: .notRunning), style: layout.style)
    try require((empty as NSDictionary).isEqual(explicit as NSDictionary), "missing readings")
    try require(
        try gif(empty, at: layout.positions.gpt).frames.first?.pixels
            == layout.pictures(.notRunning)[0].pixels.map(Optional.init),
        "missing readings are not drawn as notRunning"
    )
}

func testMeterTextAndDivider() throws { try checkTextAndDivider(meterLayout) }
func testMeterImages() throws { try checkImages(meterLayout) }
func testMeterGIFFormat() throws { try checkGIFFormat(meterLayout) }
func testMeterGIFPixels() throws { try checkGIFPixels(meterLayout) }
func testMeterUsageSweep() throws { try checkDrawing(meterLayout, sweepScenarios) }
func testMeterMissingData() throws { try checkMissingData(meterLayout) }
func testIconTextAndDivider() throws { try checkTextAndDivider(iconLayout) }
func testIconImages() throws { try checkImages(iconLayout) }
func testIconGIFFormat() throws { try checkGIFFormat(iconLayout) }
func testIconGIFPixels() throws { try checkGIFPixels(iconLayout) }
func testIconUsageSweep() throws { try checkDrawing(iconLayout, sweepScenarios) }
func testIconMissingData() throws { try checkMissingData(iconLayout) }

/// Hand-written lengths, so a wrong helper above cannot agree with a wrong builder.
func testUsageFillBoundaryValues() throws {
    let cases: [(percent: Int, meter: Int, icon: Int, color: String?)] = [
        (-1, 0, 0, nil), (0, 0, 0, nil), (1, 1, 1, "#1D9E75"), (50, 15, 4, "#1D9E75"),
        (69, 20, 6, "#1D9E75"), (70, 21, 6, "#EF9F27"), (89, 26, 8, "#EF9F27"),
        (90, 27, 8, "#E24B4A"), (99, 29, 8, "#E24B4A"), (100, 30, 9, "#E24B4A"),
        (101, 30, 9, "#E24B4A")
    ]
    var problems: [String] = []
    for c in cases {
        let s = Scenario(gpt: .idle, claude: .idle, gptPercent: (c.percent, c.percent))
        let meter = try rasterize(try drawCommands(try payload(s, style: .meter)))
        let widths = [1, 2, 3, 5].map { y in (22..<52).filter { meter[$0, y] != trackColor }.count }
        let meterColors = Set([1, 2, 3, 5].map { meter[22, $0] })
        if widths != [c.meter, c.meter, c.meter, c.meter] || meterColors != [c.color ?? trackColor] {
            problems.append("meter \(c.percent)%: widths \(widths) colours \(meterColors)")
        }
        let icon = try rasterize(try drawCommands(try payload(s, style: .icon)))
        let heights = [0, 1, 3, 4].map { x in (7..<16).filter { icon[x, $0] != trackColor }.count }
        let iconColors = Set([0, 1, 3, 4].map { icon[$0, 15] })
        if heights != [c.icon, c.icon, c.icon, c.icon] || iconColors != [c.color ?? trackColor] {
            problems.append("icon \(c.percent)%: heights \(heights) colours \(iconColors)")
        }
    }
    try requireNone(problems, "usage fill", showing: 6)
}

// MARK: - meter / icon preview

func testNewStyleLabels() throws {
    for layout in [meterLayout, iconLayout] {
        let got = labelList(TC002Artwork.labels(style: layout.style))
        try require(got == labelList(layout.labels), "\(layout.style): \(got)")
    }
}

/// 0...30 covers more than one loop of every GIF; the last is a real clock tick.
let previewFrames = Array(0...30) + [140, 8_000_000_003]

func checkPreview(_ layout: Layout) throws {
    var problems: [String] = []
    for pair in statePairs {
        for frame in previewFrames {
            let s = Scenario(gpt: pair.gpt, claude: pair.claude)
            let canvas = try preview(s, style: layout.style, frame: frame)
            let expected = try expectedScreen(layout, s, frame: frame)
            if canvas != expected {
                problems.append("\(pair) frame \(frame): pixel \(canvas.firstDifference(from: expected))")
            }
        }
    }
    try requireNone(problems, "\(layout.style) preview")
}

func testMeterPreviewPixels() throws { try checkPreview(meterLayout) }
func testIconPreviewPixels() throws { try checkPreview(iconLayout) }

func testPreviewUsageBars() throws {
    var problems: [String] = []
    for layout in [meterLayout, iconLayout] {
        for s in presenceScenarios + sweepScenarios {
            let canvas = try preview(s, style: layout.style, frame: 3)
            let expected = try expectedScreen(layout, s, frame: 3)
            if canvas != expected {
                problems.append("\(layout.style) \(s.name): pixel \(canvas.firstDifference(from: expected))")
            }
        }
    }
    try requireNone(problems, "preview usage bars")
}

/// Ties the preview's ticks to the GIF frames with literal frame indices.
func testPreviewSamplingOfUnevenDelays() throws {
    let cases: [(layout: Layout, state: ActivityState, indices: [Int])] = [
        (iconLayout, .generating, [0, 0, 1, 2, 2, 3, 0, 0, 1, 2, 2, 3]),
        (iconLayout, .completed, [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0]),
        (iconLayout, .needsAttention, [0, 0, 0, 0, 1, 1, 1, 0]),
        (meterLayout, .generating, [0, 0, 1, 1, 2, 2, 3, 3, 0]),
        (meterLayout, .error, [0, 0, 1, 1, 0])
    ]
    for c in cases {
        let s = Scenario(gpt: c.state, claude: .idle)
        let pictures = c.layout.pictures(c.state)
        let position = c.layout.positions.gpt
        for (frame, index) in c.indices.enumerated() {
            let canvas = try preview(s, style: c.layout.style, frame: frame)
            var expected = canvas
            try overlay(&expected, pictures[index].pixels, at: position, width: c.layout.size.width)
            try require(
                canvas == expected,
                "\(c.layout.style) \(c.state) frame \(frame) must show GIF frame \(index)"
            )
        }
    }
}

/// The preview must equal what the clock composes from the payload's own GIFs.
func testPreviewMatchesPayloadGIFs() throws {
    var problems: [String] = []
    for layout in [meterLayout, iconLayout] {
        for pair in statePairs {
            let s = Scenario(gpt: pair.gpt, claude: pair.claude, gptPercent: (92, 40), claudePercent: (1, 70))
            do {
                let result = try payload(s, style: layout.style)
                let drawing = try rasterize(try drawCommands(result))
                let sides = try [layout.positions.gpt, layout.positions.claude].map { position in
                    (position, try gif(result, at: position))
                }
                for frame in previewFrames {
                    var clock = drawing
                    for (position, decoded) in sides {
                        let shown = sample(
                            decoded.frames.map { frame in
                                Picture(
                                    pixels: frame.pixels.map { $0 ?? black },
                                    milliseconds: decoded.frames.count > 1 ? frame.delayCentiseconds * 10 : 0
                                )
                            },
                            frame: frame
                        )
                        try overlay(&clock, shown.pixels, at: position, width: decoded.width)
                    }
                    let canvas = try preview(s, style: layout.style, frame: frame)
                    if canvas != clock {
                        problems.append("\(layout.style) \(pair) frame \(frame): \(canvas.firstDifference(from: clock))")
                        break
                    }
                }
            } catch {
                problems.append("\(layout.style) \(pair): \(error)")
            }
        }
    }
    try requireNone(problems, "preview differs from payload")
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

func matches(_ pattern: String, _ text: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
}

let panelPath = "Sources/AIStatusLight/TC002PreviewPanel.swift"

func testGIFEncoderFileDependsOnlyOnFoundation() throws {
    let text = try unwrap(try? source("Sources/AIStatusLight/TC002GIF.swift"), "TC002GIF.swift does not exist")
    let imports = text.components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { matches(#"^(@\w+\s+)?import\s"#, $0) }
    try require(imports == ["import Foundation"], "imports are \(imports)")
}

func testPanelPassesUsageToRectangles() throws {
    let panel = try source(panelPath)
    try require(panel.contains("monitor.chatGPTUsage"), "panel does not read monitor.chatGPTUsage")
    try require(panel.contains("monitor.claudeUsage"), "panel does not read monitor.claudeUsage")
    try require(
        matches(#"TC002Artwork\.rectangles\([^)]*\bchatGPTUsage:[^)]*\bclaudeUsage:"#, panel),
        "rectangles is not given both usages"
    )
}

func testPanelLabelsUseRectY() throws {
    let panel = try source(panelPath)
    try require(panel.contains("label.rect[1]"), "label.rect[1] is not used")
    try require(!matches(#"offset\([^\n]*\by:\s*-1\s*\)"#, panel), "label offset y is still fixed at -1")
}

/// meter and icon need the running tick, as normal does.
func testPanelFrameIsNotOnlyForNormal() throws {
    try require(
        !matches(#"style\s*==\s*\.normal\s*\?\s*tick"#, try source(panelPath)),
        "only the normal style gets the running tick; meter/icon fall into the mascot's pose counter"
    )
}

func testPickerListsAllStyles() throws {
    let view = try source("Sources/AIStatusLight/DashboardView.swift")
    try require(matches(#"ForEach\(TC002AnimationStyle\.allCases"#, view), "picker does not iterate allCases")
    try require(view.contains("$monitor.tc002AnimationStyle"), "no control bound to the style")
}

// MARK: - Test harness

// MARK: - Round symbols

/// Checked on the GIFs the payload actually carries, not on the contract above:
/// the lit pixels of all frames together must fill a square and mirror left to
/// right, top to bottom and across the diagonal.
func checkRound(_ layout: Layout, _ roundStates: [ActivityState]) throws {
    var problems: [String] = []
    for state in roundStates {
        for app in AIApp.allCases {
            let position = app == .chatGPT ? layout.positions.gpt : layout.positions.claude
            let decoded = try gif(
                try payload(Scenario(gpt: state, claude: state), style: layout.style), at: position
            )
            var lit: Set<[Int]> = []
            for frame in decoded.frames {
                let points = frame.pixels.indices
                    .filter { frame.pixels[$0] != black }
                    .map { [$0 % decoded.width, $0 / decoded.width] }
                if points.isEmpty { continue } // the dark half of a blink
                lit.formUnion(points)
                let problem = roundProblem(Set(points), exactSymmetry: state != .generating)
                if let problem { problems.append("\(state) \(app): \(problem)") }
            }
            if let problem = roundProblem(lit, exactSymmetry: true) {
                problems.append("\(state) \(app) (all frames): \(problem)")
            }
        }
    }
    try requireNone(problems, "\(layout.style) symbols are not round")
}

func roundProblem(_ points: Set<[Int]>, exactSymmetry: Bool) -> String? {
    let xs = points.map { $0[0] }, ys = points.map { $0[1] }
    guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else {
        return "nothing is lit"
    }
    if right - left != bottom - top { return "\(right - left + 1)x\(bottom - top + 1) is not square" }
    guard exactSymmetry else { return nil }
    for point in points {
        let dx = point[0] - left, dy = point[1] - top, side = right - left
        for (x, y) in [(side - dx, dy), (dx, side - dy), (dy, dx)]
        where !points.contains([left + x, top + y]) {
            return "(\(point[0]),\(point[1])) has no mirror pixel"
        }
    }
    return nil
}

func testMeterLampsAreRound() throws { try checkRound(meterLayout, states) }
func testIconCirclesAreRound() throws { try checkRound(iconLayout, [.idle, .generating]) }

/// A lamp stays clear of the label text, the usage bars and the divider.
func testMeterLampsDoNotOverlap() throws {
    let scenario = Scenario(gpt: .idle, claude: .idle, gptPercent: (100, 100), claudePercent: (100, 100))
    let result = try payload(scenario, style: .meter)
    let drawing = try rasterize(try drawCommands(result))
    let labels = try unwrap(result["text"] as? [[String: Any]], "no text")
        .compactMap { $0["rect"] as? [Int] }
    for position in [meterLayout.positions.gpt, meterLayout.positions.claude] {
        let decoded = try gif(result, at: position)
        for y in position[1]..<(position[1] + decoded.height) {
            for x in position[0]..<(position[0] + decoded.width) {
                try require(drawing[x, y] == black, "lamp covers a bar or divider at (\(x),\(y))")
                try require(
                    !labels.contains { x >= $0[0] && x < $0[0] + $0[2] && y >= $0[1] && y < $0[1] + $0[3] },
                    "lamp covers a label at (\(x),\(y))"
                )
            }
        }
    }
}

let tests: [(String, () throws -> Void)] = [
    ("RD-01 testMeterLampsAreRound", testMeterLampsAreRound),
    ("RD-02 testIconCirclesAreRound", testIconCirclesAreRound),
    ("RD-03 testMeterLampsDoNotOverlap", testMeterLampsDoNotOverlap),
    ("HR-01 testDecoderMatchesImageIOOnExistingGIFs", testDecoderMatchesImageIOOnExistingGIFs),
    ("HR-02 testDecoderMatchesImageIOOnLargeGIF", testDecoderMatchesImageIOOnLargeGIF),
    ("HR-03 testDecoderRejectsBrokenGIFs", testDecoderRejectsBrokenGIFs),
    ("HR-04 testContractArtworkIsConsistent", testContractArtworkIsConsistent),
    ("ST-01 testStyleCasesRawValuesAndTitles", testStyleCasesRawValuesAndTitles),
    ("ST-02 testSettingsDefaultAndUnknownValues", testSettingsDefaultAndUnknownValues),
    ("ST-03 testSettingsPersistNewStyles", testSettingsPersistNewStyles),
    ("ST-04 testFrameIntervalOfNewStyles", testFrameIntervalOfNewStyles),
    ("OL-01 testOldPayloadBytesMatchMain", testOldPayloadBytesMatchMain),
    ("OL-02 testOldPayloadUsageSweepMatchesMain", testOldPayloadUsageSweepMatchesMain),
    ("OL-03 testOldRectanglesMatchMainAndIgnoreUsage", testOldRectanglesMatchMainAndIgnoreUsage),
    ("OL-04 testOldLabelsAndIntervalsMatchMain", testOldLabelsAndIntervalsMatchMain),
    ("LM-04 testDrawAndImageLimitsForEveryStyle", testDrawAndImageLimitsForEveryStyle),
    ("MT-01 testMeterTextAndDivider", testMeterTextAndDivider),
    ("MT-02 testMeterImages", testMeterImages),
    ("MT-03 testMeterGIFFormat", testMeterGIFFormat),
    ("MT-04 testMeterGIFPixels", testMeterGIFPixels),
    ("MT-05 testMeterUsageSweep", testMeterUsageSweep),
    ("MT-06 testMeterMissingData", testMeterMissingData),
    ("IC-01 testIconTextAndDivider", testIconTextAndDivider),
    ("IC-02 testIconImages", testIconImages),
    ("IC-03 testIconGIFFormat", testIconGIFFormat),
    ("IC-04 testIconGIFPixels", testIconGIFPixels),
    ("IC-05 testIconUsageSweep", testIconUsageSweep),
    ("IC-06 testIconMissingData", testIconMissingData),
    ("UB-01 testUsageFillBoundaryValues", testUsageFillBoundaryValues),
    ("PR-01 testNewStyleLabels", testNewStyleLabels),
    ("PR-02 testMeterPreviewPixels", testMeterPreviewPixels),
    ("PR-03 testIconPreviewPixels", testIconPreviewPixels),
    ("PR-04 testPreviewUsageBars", testPreviewUsageBars),
    ("PR-05 testPreviewSamplingOfUnevenDelays", testPreviewSamplingOfUnevenDelays),
    ("PR-06 testPreviewMatchesPayloadGIFs", testPreviewMatchesPayloadGIFs),
    ("SC-01 testGIFEncoderFileDependsOnlyOnFoundation", testGIFEncoderFileDependsOnlyOnFoundation),
    ("SC-02 testPanelPassesUsageToRectangles", testPanelPassesUsageToRectangles),
    ("SC-03 testPanelLabelsUseRectY", testPanelLabelsUseRectY),
    ("SC-04 testPanelFrameIsNotOnlyForNormal", testPanelFrameIsNotOnlyForNormal),
    ("SC-05 testPickerListsAllStyles", testPickerListsAllStyles)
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
print("TC002 display mode verification: \(tests.count) tests, \(failures) failed")
exit(failures == 0 ? 0 : 1)
