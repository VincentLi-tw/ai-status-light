import Foundation

/// Why a usage query failed. Messages are shown in the UI as they are, so they
/// name the actual cause and never carry tool output or credentials.
enum UsageError: Error, Equatable, LocalizedError {
    case toolNotFound(String)
    case notSignedIn
    case timedOut
    case network
    case httpStatus(Int)
    case unrecognizedOutput
    case noSubscriptionData
    case processFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .toolNotFound(let name): return "找不到 \(name) 指令，請確認已安裝"
        case .notSignedIn: return "尚未登入或登入已過期，請重新登入"
        case .timedOut: return "查詢逾時"
        case .network: return "網路連線失敗"
        case .httpStatus(let code): return "伺服器回應 HTTP \(code)"
        case .unrecognizedOutput: return "回傳內容格式無法辨識"
        case .noSubscriptionData: return "這個帳號沒有訂閱額度資料"
        case .processFailed(let code): return "指令執行失敗（代碼 \(code)）"
        }
    }
}

enum UsageFreshness {
    static let maximumAge: TimeInterval = 1200

    /// A `resetsAt` equal to `fetchedAt` means the source gave no reset time.
    static func isStale(
        fiveHour: UsageWindow,
        weekly: UsageWindow,
        fetchedAt: Date,
        now: Date
    ) -> Bool {
        now.timeIntervalSince(fetchedAt) > maximumAge
            || [fiveHour, weekly].contains { $0.resetsAt != fetchedAt && $0.resetsAt < now }
    }
}

/// Finds the `claude` / `codex` executables. An app started from Finder gets a
/// very short PATH, so the usual install locations are checked first and the
/// login shell is asked only when none of them match.
enum ToolLocator {
    static func locate(
        _ name: String,
        extraCandidates: [String] = [],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let home = homeDirectory.path
        let directories = [
            "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.claude/local",
            "\(home)/.npm-global/bin", "\(home)/.bun/bin", "\(home)/.volta/bin"
        ]
        let candidates = directories.map { "\($0)/\(name)" } + extraCandidates
        if let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: path)
        }
        return askLoginShell(for: name)
    }

    /// Output goes to a file: reading a pipe would wait for every background
    /// job the profile leaves behind, past the time limit.
    private static func askLoginShell(for name: String) -> URL? {
        let fileManager = FileManager.default
        let outputURL = fileManager.temporaryDirectory
            .appendingPathComponent("aisl-which-\(UUID().uuidString)")
        guard fileManager.createFile(
            atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]
        ), let output = try? FileHandle(forWritingTo: outputURL) else {
            return nil
        }
        defer { try? fileManager.removeItem(at: outputURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v \(name)"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard finished.wait(timeout: .now() + 5) == .success else {
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        let text = String(decoding: (try? Data(contentsOf: outputURL)) ?? Data(), as: UTF8.self)
        let path = text.split(separator: "\n").last.map(String.init) ?? ""
        return path.hasPrefix("/") && fileManager.isExecutableFile(atPath: path)
            ? URL(fileURLWithPath: path)
            : nil
    }

    /// npm-installed CLIs need `node` on PATH.
    static func environment(for executable: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let extra = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
        environment["PATH"] = (extra + [environment["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        return environment
    }
}

/// Ends a child process and waits until it has been reaped. Call only off the
/// main thread; `finished` is signalled by the process's termination handler.
func stopProcess(_ process: Process, finished: DispatchSemaphore, gracePeriod: TimeInterval) {
    if finished.wait(timeout: .now() + gracePeriod) == .success { return }
    process.terminate()
    if finished.wait(timeout: .now() + 0.5) == .success { return }
    kill(process.processIdentifier, SIGKILL)
    _ = finished.wait(timeout: .now() + 5)
}
