import Foundation

/// One observation from either Claude source. Either window may be missing.
struct ClaudeUsageReading {
    let fiveHour: UsageWindow?
    let weekly: UsageWindow?
    let capturedAt: Date
    let source: UsageSource
}

/// Reads the file written by the statusline bridge:
/// `{"captured_at":<epoch>,"rate_limits":{"five_hour":{...},"seven_day":{...}}}`
enum ClaudeStatuslineParser {
    static func parse(_ data: Data) -> ClaudeUsageReading? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let capturedAt = number(root["captured_at"]),
              let limits = root["rate_limits"] as? [String: Any] else {
            return nil
        }
        let fiveHour = window(limits["five_hour"])
        let weekly = window(limits["seven_day"])
        guard fiveHour != nil || weekly != nil else { return nil }
        return ClaudeUsageReading(
            fiveHour: fiveHour,
            weekly: weekly,
            capturedAt: Date(timeIntervalSince1970: capturedAt),
            source: .statusline
        )
    }

    private static func window(_ value: Any?) -> UsageWindow? {
        guard let object = value as? [String: Any],
              let percent = number(object["used_percentage"]),
              let reset = number(object["resets_at"]) else {
            return nil
        }
        return UsageWindow(
            percentUsed: Int(min(max(percent, 0), 1000).rounded()),
            resetsAt: Date(timeIntervalSince1970: reset)
        )
    }

    /// JSON booleans bridge to NSNumber too, and must not count.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return number.doubleValue
    }
}

/// Parses the human-readable text of `claude -p /usage`. Unknown lines
/// (warnings, hook noise, per-model weeks) are ignored.
enum ClaudeCLIUsageParser {
    static func parse(_ text: String, now: Date) throws -> ClaudeUsageReading {
        // Colour codes would hide the line prefixes.
        let lines = text
            .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let fiveHour = window(in: lines, prefix: "Current session:", now: now)
        let weekly = window(in: lines, prefix: "Current week (all models):", now: now)

        guard fiveHour != nil || weekly != nil else {
            if text.contains("Not logged in") { throw UsageError.notSignedIn }
            if text.contains("Total cost:") { throw UsageError.noSubscriptionData }
            throw UsageError.unrecognizedOutput
        }
        return ClaudeUsageReading(
            fiveHour: fiveHour,
            weekly: weekly,
            capturedAt: now,
            source: .claudeCLI
        )
    }

    private static func window(in lines: [String], prefix: String, now: Date) -> UsageWindow? {
        guard let line = lines.first(where: { $0.hasPrefix(prefix) }),
              let used = captures(#"(\d+(?:\.\d+)?)% used"#, in: line),
              let percent = Double(used[0]) else {
            return nil
        }
        // A line with no reset at all is an unused window; `now` marks it unknown.
        var resetsAt = now
        if line.contains("resets") {
            guard let date = resetDate(in: line, now: now) else { return nil }
            resetsAt = date
        }
        return UsageWindow(percentUsed: Int(min(percent, 1000).rounded()), resetsAt: resetsAt)
    }

    /// "resets Dec 28 at 7:50pm (Asia/Taipei)", optionally with ", 2027", without
    /// minutes, or without the date.
    private static func resetDate(in line: String, now: Date) -> Date? {
        let pattern = #"resets (?:([A-Z][a-z]{2}) (\d{1,2})(?:, (\d{4}))? at )?"#
            + #"(\d{1,2})(?::(\d{2}))?([ap]m) \(([^)]+)\)"#
        guard let parts = captures(pattern, in: line),
              let hour = Int(parts[3]), (1...12).contains(hour),
              let zone = TimeZone(identifier: parts[6]) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var components = DateComponents()
        components.hour = hour % 12 + (parts[5] == "pm" ? 12 : 0)
        components.minute = Int(parts[4]) ?? 0
        guard components.minute! < 60 else { return nil }

        if parts[0].isEmpty {
            return calendar.nextDate(
                after: now, matching: components, matchingPolicy: .nextTime
            )
        }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard let month = months.firstIndex(of: parts[0]),
              let day = Int(parts[1]), (1...31).contains(day) else {
            return nil
        }
        components.month = month + 1
        components.day = day
        if let year = Int(parts[2]) {
            components.year = year
            return calendar.date(from: components)
        }
        // No year printed: take the one that lands closest to now.
        let thisYear = calendar.component(.year, from: now)
        return (thisYear - 1 ... thisYear + 1)
            .compactMap { year -> Date? in
                components.year = year
                return calendar.date(from: components)
            }
            .min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
    }

    /// Capture groups of the first match; unmatched optional groups are "".
    private static func captures(_ pattern: String, in line: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: line, range: NSRange(line.startIndex..., in: line)
              ) else {
            return nil
        }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
    }
}

/// Combines readings window by window. Statusline numbers can come from an idle
/// session that still remembers old values, so they may not move a window
/// backwards; CLI readings are queried live and always win.
struct ClaudeUsageAccumulator {
    private struct Slot {
        let window: UsageWindow
        let capturedAt: Date
    }

    private static let sameWindowTolerance: TimeInterval = 300

    private var fiveHour: Slot?
    private var weekly: Slot?
    private var fetchedAt: Date?
    private var source = UsageSource.unknown

    init() {}

    mutating func apply(_ reading: ClaudeUsageReading) {
        let acceptedFiveHour = Self.accept(reading.fiveHour, from: reading, into: &fiveHour)
        let acceptedWeekly = Self.accept(reading.weekly, from: reading, into: &weekly)
        // The bridge file is re-read every minute, so an already seen reading
        // must not take the timestamp back from a newer one.
        if acceptedFiveHour || acceptedWeekly,
           reading.capturedAt >= (fetchedAt ?? .distantPast) {
            fetchedAt = reading.capturedAt
            source = reading.source
        }
    }

    var usage: ClaudeUsage? {
        guard let fiveHour, let weekly, let fetchedAt else { return nil }
        return ClaudeUsage(
            fiveHour: Self.output(fiveHour, fetchedAt: fetchedAt),
            weekly: Self.output(weekly, fetchedAt: fetchedAt),
            fetchedAt: fetchedAt,
            source: source
        )
    }

    /// "Reset time unknown" is encoded as `resetsAt == fetchedAt`, and has to
    /// stay that way when the other window was updated later.
    private static func output(_ slot: Slot, fetchedAt: Date) -> UsageWindow {
        guard slot.window.resetsAt == slot.capturedAt else { return slot.window }
        return UsageWindow(percentUsed: slot.window.percentUsed, resetsAt: fetchedAt)
    }

    private static func accept(
        _ window: UsageWindow?,
        from reading: ClaudeUsageReading,
        into slot: inout Slot?
    ) -> Bool {
        guard let window else { return false }
        if let current = slot {
            if reading.capturedAt < current.capturedAt { return false }
            if reading.source == .statusline {
                let shift = window.resetsAt.timeIntervalSince(current.window.resetsAt)
                if shift < -sameWindowTolerance { return false }
                if shift <= sameWindowTolerance,
                   window.percentUsed < current.window.percentUsed {
                    return false
                }
            }
        }
        slot = Slot(window: window, capturedAt: reading.capturedAt)
        return true
    }
}

/// `/usage` through the CLI is only a fill-in for when the statusline is quiet.
enum ClaudeUsagePolicy {
    static let statuslineLifetime: TimeInterval = 600
    static let minimumCLIInterval: TimeInterval = 900

    static func shouldRunCLI(
        statuslineCapturedAt: Date?,
        lastCLIAttempt: Date?,
        now: Date,
        manual: Bool
    ) -> Bool {
        if manual { return true }
        if let statuslineCapturedAt,
           now.timeIntervalSince(statuslineCapturedAt) <= statuslineLifetime {
            return false
        }
        if let lastCLIAttempt, now.timeIntervalSince(lastCLIAttempt) < minimumCLIInterval {
            return false
        }
        return true
    }
}
