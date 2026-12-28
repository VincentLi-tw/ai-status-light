import Foundation

/// Reads ChatGPT/Codex rate limits from `codex app-server` (JSON-RPC, one
/// message per line on stdio). Codex handles its own sign-in, so no token is
/// read here. One short-lived server per query; the periodic query makes the
/// `account/rateLimits/updated` subscription unnecessary.
struct CodexAppServerClient {
    private let executableURL: URL?
    private let timeout: TimeInterval

    init(executableURL: URL?, timeout: TimeInterval) {
        self.executableURL = executableURL
        self.timeout = timeout
    }

    func fetchUsage() async throws -> ChatGPTUsage {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try run() })
            }
        }
    }

    /// Windows are told apart by their length, not by primary/secondary order.
    static func parseRateLimits(_ result: [String: Any], now: Date) throws -> ChatGPTUsage {
        guard let limits = result["rateLimits"] as? [String: Any] else {
            throw UsageError.unrecognizedOutput
        }
        var windows: [Int: UsageWindow] = [:]
        for key in ["primary", "secondary"] {
            guard let window = limits[key] as? [String: Any],
                  let minutes = (window["windowDurationMins"] as? NSNumber)?.intValue,
                  let percent = (window["usedPercent"] as? NSNumber)?.doubleValue else {
                continue
            }
            let reset = (window["resetsAt"] as? NSNumber)?.doubleValue
            windows[minutes] = UsageWindow(
                percentUsed: Int(min(max(percent, 0), 1000).rounded()),
                resetsAt: reset.map(Date.init(timeIntervalSince1970:)) ?? now
            )
        }
        let fiveHour = windows[300]
        let weekly = windows[10_080]
        guard fiveHour != nil || weekly != nil else { throw UsageError.unrecognizedOutput }
        let unused = UsageWindow(percentUsed: 0, resetsAt: now)
        return ChatGPTUsage(
            fiveHour: fiveHour ?? unused,
            weekly: weekly ?? unused,
            fetchedAt: now,
            source: .codexAppServer
        )
    }

    private func run() throws -> ChatGPTUsage {
        guard let executableURL,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw UsageError.toolNotFound("codex")
        }

        let input = Pipe()
        let output = Pipe()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["app-server"]
        process.environment = ToolLocator.environment(for: executableURL)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        // Writing to a server that already exited must not raise SIGPIPE.
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try process.run()
        } catch {
            throw UsageError.toolNotFound("codex")
        }

        var connection = Connection(
            writer: writer,
            reader: output.fileHandleForReading.fileDescriptor,
            deadline: Date().addingTimeInterval(timeout)
        )
        do {
            connection.send([
                "id": 1,
                "method": "initialize",
                "params": ["clientInfo": ["name": "ai-status-light", "version": "1"]]
            ])
            _ = try connection.response(id: 1)
            connection.send(["method": "initialized"])
            connection.send(["id": 2, "method": "account/rateLimits/read"])
            let result = try connection.response(id: 2)
            let usage = try Self.parseRateLimits(result, now: Date())
            try? writer.close()
            stopProcess(process, finished: finished, gracePeriod: 0.3)
            return usage
        } catch Connection.Closed.endOfOutput {
            try? writer.close()
            stopProcess(process, finished: finished, gracePeriod: 1)
            let status = process.terminationStatus
            throw status == 0 ? UsageError.unrecognizedOutput : .processFailed(status)
        } catch {
            try? writer.close()
            stopProcess(process, finished: finished, gracePeriod: 0)
            throw error
        }
    }

    private struct Connection {
        enum Closed: Error { case endOfOutput }

        let writer: FileHandle
        let reader: Int32
        let deadline: Date
        private var buffer = Data()

        init(writer: FileHandle, reader: Int32, deadline: Date) {
            self.writer = writer
            self.reader = reader
            self.deadline = deadline
        }

        /// A failed write shows up as end of output on the next read.
        func send(_ message: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
            data.append(0x0A)
            try? writer.write(contentsOf: data)
        }

        /// Skips notifications, other ids and non-JSON log lines.
        mutating func response(id: Int) throws -> [String: Any] {
            while true {
                let line = try nextLine()
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      message["method"] == nil,
                      (message["id"] as? NSNumber)?.intValue == id else {
                    continue
                }
                if let error = message["error"] as? [String: Any] {
                    let text = (error["message"] as? String ?? "").lowercased()
                    if text.contains("authentication") || text.contains("not logged in") {
                        throw UsageError.notSignedIn
                    }
                    throw UsageError.processFailed((error["code"] as? NSNumber)?.int32Value ?? -1)
                }
                guard let result = message["result"] as? [String: Any] else {
                    throw UsageError.unrecognizedOutput
                }
                return result
            }
        }

        private mutating func nextLine() throws -> Data {
            while true {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    return line
                }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw UsageError.timedOut }
                var descriptor = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, Int32(min(remaining, 3600) * 1000) + 1)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                var chunk = [UInt8](repeating: 0, count: 65_536)
                let count = read(reader, &chunk, chunk.count)
                guard count > 0 else { throw Closed.endOfOutput }
                buffer.append(contentsOf: chunk[0..<count])
            }
        }
    }
}
