import Foundation

enum VerificationError: Error {
    case failed(String)
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw VerificationError.failed(message) }
}

func decodedPayload(
    chatGPT: ActivityState,
    claude: ActivityState
) throws -> [String: Any] {
    let now = Date()
    let readings = [
        AppReading(app: .chatGPT, state: chatGPT, processIdentifier: nil, observedAt: now),
        AppReading(app: .claude, state: claude, processIdentifier: nil, observedAt: now)
    ]
    let data = try TC002PayloadBuilder.makePayload(readings: readings, style: .mascot)
    guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw VerificationError.failed("Payload is not a JSON object")
    }
    return payload
}

do {
    let mixed = try decodedPayload(chatGPT: .generating, claude: .idle)
    let mixedImages = mixed["image"] as? [[String: Any]] ?? []
    let mixedDraw = mixed["draw"] as? [[String: Any]] ?? []
    let mixedText = mixed["text"] as? [[String: Any]] ?? []
    try require(mixedImages.count == 2, "Generating GPT + idle Claw should use two GIFs")
    try require(
        (mixedImages[0]["data"] as? String)?.hasPrefix("data:image/gif;base64,") == true,
        "Animated indicator must be an embedded GIF"
    )
    try require(
        mixedText.compactMap { $0["content"] as? String } == ["GPT", "CLAW"],
        "Both brand labels must be present"
    )
    try require(mixedDraw.count <= 32, "Pixel artwork must fit TC002's draw-command limit")
    guard let idleClaw = mixedImages.first(where: {
        ($0["position"] as? [Int]) == [31, 7]
    }),
    let dataURL = idleClaw["data"] as? String,
    let encoded = dataURL.split(separator: ",", maxSplits: 1).last,
    let decoded = Data(base64Encoded: String(encoded)) else {
        throw VerificationError.failed("Idle Claw animation must be a decodable embedded GIF")
    }
    try require(decoded.starts(with: Data("GIF8".utf8)), "Idle Claw animation must be a GIF")

    let animated = try decodedPayload(chatGPT: .needsAttention, claude: .error)
    let animatedImages = animated["image"] as? [[String: Any]] ?? []
    let animatedDraw = animated["draw"] as? [[String: Any]] ?? []
    try require(animatedImages.count == 2, "Both animated states must have a GIF")
    try require(animatedImages.count <= 3, "TC002 supports at most three GIF elements")
    try require(animatedDraw.count <= 32, "TC002 supports at most 32 draw commands")

    let staticPayload = try decodedPayload(chatGPT: .inaccessible, claude: .notRunning)
    let staticDraw = staticPayload["draw"] as? [[String: Any]] ?? []
    let serialized = try JSONSerialization.data(withJSONObject: staticDraw)
    let staticText = String(data: serialized, encoding: .utf8) ?? ""
    try require(staticText.contains("#6E43A3"), "Inaccessible GPT mark must be purple")
    try require(staticText.contains("#6B3B20"), "Not-running Claw must be dim orange")

    let now = Date()
    let usageReadings = [
        AppReading(app: .chatGPT, state: .generating, processIdentifier: nil, observedAt: now),
        AppReading(app: .claude, state: .idle, processIdentifier: nil, observedAt: now)
    ]
    let usage = ChatGPTUsage(
        fiveHour: UsageWindow(percentUsed: 92, resetsAt: now),
        weekly: UsageWindow(percentUsed: 40, resetsAt: now),
        fetchedAt: now
    )
    let usageData = try TC002PayloadBuilder.makePayload(
        readings: usageReadings, chatGPTUsage: usage, style: .mascot
    )
    guard let usagePayload = try JSONSerialization.jsonObject(with: usageData) as? [String: Any] else {
        throw VerificationError.failed("Usage payload is not a JSON object")
    }
    let usageImages = usagePayload["image"] as? [[String: Any]] ?? []
    let usageDraw = usagePayload["draw"] as? [[String: Any]] ?? []
    try require(usageImages.count == 2, "GPT and idle Claw animations must stay full size next to usage bars")
    try require(usageDraw.count <= 32, "TC002 supports at most 32 draw commands")
    let usageSerialized = try JSONSerialization.data(withJSONObject: usageDraw)
    let usageText = String(data: usageSerialized, encoding: .utf8) ?? ""
    try require(usageText.contains("#E24B4A"), "92% used must render the red bar color")
    try require(usageText.contains("#1D9E75"), "40% used must render the green bar color")

    let bothUsageReadings = [
        AppReading(app: .chatGPT, state: .needsAttention, processIdentifier: nil, observedAt: now),
        AppReading(app: .claude, state: .error, processIdentifier: nil, observedAt: now)
    ]
    let claudeUsage = ClaudeUsage(
        fiveHour: UsageWindow(percentUsed: 23, resetsAt: now),
        weekly: UsageWindow(percentUsed: 16, resetsAt: now),
        fetchedAt: now
    )
    let bothUsageData = try TC002PayloadBuilder.makePayload(
        readings: bothUsageReadings,
        chatGPTUsage: usage,
        claudeUsage: claudeUsage,
        style: .mascot
    )
    guard let bothUsagePayload = try JSONSerialization.jsonObject(with: bothUsageData) as? [String: Any] else {
        throw VerificationError.failed("Combined usage payload is not a JSON object")
    }
    let bothImages = bothUsagePayload["image"] as? [[String: Any]] ?? []
    let bothDraw = bothUsagePayload["draw"] as? [[String: Any]] ?? []
    try require(bothImages.count == 2, "Both animated icons must stay alongside usage bars on both halves")
    try require(bothDraw.count <= 32, "TC002 supports at most 32 draw commands even with both usage bars")

    print("TC002 payload verification passed")
} catch {
    fputs("TC002 payload verification failed: \(error)\n", stderr)
    exit(1)
}
