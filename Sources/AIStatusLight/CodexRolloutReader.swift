import Foundation

/// Fallback that needs no installation: reads the turn lifecycle events Codex
/// appends to ~/.codex/sessions/**/rollout-*.jsonl. Only the event type, its
/// timestamp and the session id are kept.
final class CodexRolloutReader {
    private struct Tracked {
        var session: String?
        /// Bytes consumed, always ending at a line boundary.
        var offset: UInt64 = 0
        var size: UInt64 = 0
        var phase: SessionPhase?
        var eventDate = Date.distantPast
    }

    private static let maximumAge: TimeInterval = 24 * 60 * 60
    private static let markers = ["task_started", "task_complete", "turn_aborted"].map { Data($0.utf8) }
    private static let newline = UInt8(ascii: "\n")

    private let sessionsDirectory: URL
    private let rescanInterval: TimeInterval
    private var lastScan: Date?
    private var tracked: [URL: Tracked] = [:]

    init(sessionsDirectory: URL, rescanInterval: TimeInterval = 10) {
        self.sessionsDirectory = sessionsDirectory
        self.rescanInterval = rescanInterval
    }

    func signals(now: Date) -> [SessionSignal] {
        if lastScan.map({ now.timeIntervalSince($0) >= rescanInterval }) ?? true {
            lastScan = now
            scan(now: now)
        }

        var result: [SessionSignal] = []
        for url in Array(tracked.keys) {
            guard let status = Self.status(of: url),
                  now.timeIntervalSince(status.modified) <= Self.maximumAge else {
                tracked[url] = nil
                continue
            }
            var entry = tracked[url] ?? Tracked()
            if status.size != entry.size {
                update(&entry, from: url, size: status.size)
                tracked[url] = entry
            }
            guard let session = entry.session, let phase = entry.phase else { continue }
            result.append(SessionSignal(
                tool: .codex,
                session: session,
                phase: phase,
                eventDate: entry.eventDate,
                lastActivity: status.modified,
                toolPending: false
            ))
        }
        return result
    }

    private func scan(now: Date) {
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
                  tracked[url] == nil,
                  let status = Self.status(of: url),
                  now.timeIntervalSince(status.modified) <= Self.maximumAge else { continue }
            tracked[url] = Tracked()
        }
    }

    private static func status(of url: URL) -> (size: UInt64, modified: Date)? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let modified = TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (UInt64(info.st_size), Date(timeIntervalSince1970: modified))
    }

    private func update(_ entry: inout Tracked, from url: URL, size: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }

        if size < entry.size { entry = Tracked() }  // rewritten: start over
        entry.size = size
        if entry.session == nil { entry.session = Self.session(in: handle) }

        if entry.offset == 0 {
            readTail(&entry, handle: handle, size: size)
        } else {
            guard (try? handle.seek(toOffset: entry.offset)) != nil,
                  let data = try? handle.readToEnd(),
                  let end = data.lastIndex(of: Self.newline) else { return }
            let complete = data[data.startIndex...end]
            apply(lastEventIn: complete, to: &entry)
            entry.offset += UInt64(complete.count)
        }
    }

    /// First read of a file: widen a window at the end until it holds a
    /// lifecycle event, so large files are not parsed from the start.
    private func readTail(_ entry: inout Tracked, handle: FileHandle, size: UInt64) {
        var window: UInt64 = 64 * 1024
        while true {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil,
                  let data = try? handle.readToEnd() else { return }
            if let end = data.lastIndex(of: Self.newline) {
                var complete = data[data.startIndex...end]
                if start > 0, let first = complete.firstIndex(of: Self.newline) {
                    complete = data[(first + 1)..<(end + 1)]  // drop the cut-off line
                }
                apply(lastEventIn: complete, to: &entry)
                if entry.phase != nil || start == 0 {
                    entry.offset = start + UInt64(end - data.startIndex) + 1
                    return
                }
            } else if start == 0 {
                return
            }
            window *= 4
        }
    }

    private func apply(lastEventIn data: Data, to entry: inout Tracked) {
        for line in data.split(separator: Self.newline).reversed() {
            guard Self.markers.contains(where: { line.range(of: $0) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["type"] as? String == "event_msg",
                  let payload = object["payload"] as? [String: Any],
                  let timestamp = object["timestamp"] as? String,
                  let date = Self.date(from: timestamp) else { continue }
            switch payload["type"] as? String {
            case "task_started": entry.phase = .working
            case "task_complete": entry.phase = .finished
            case "turn_aborted": entry.phase = .interrupted
            default: continue
            }
            entry.eventDate = date
            return
        }
    }

    private static func session(in handle: FileHandle) -> String? {
        var line = Data()
        guard (try? handle.seek(toOffset: 0)) != nil else { return nil }
        while line.count < 4 * 1024 * 1024 {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { return nil }
            if let end = chunk.firstIndex(of: newline) {
                line.append(chunk[chunk.startIndex..<end])
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      object["type"] as? String == "session_meta",
                      let payload = object["payload"] as? [String: Any] else { return nil }
                return payload["session_id"] as? String ?? payload["id"] as? String
            }
            line.append(chunk)
        }
        return nil
    }

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func date(from text: String) -> Date? {
        fractionalFormatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
