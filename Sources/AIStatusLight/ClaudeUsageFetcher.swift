import Foundation

/// Asks Claude Code itself for the subscription usage (`claude -p /usage`).
/// It costs no quota and this app never touches Claude's credentials.
/// `--safe-mode` keeps the user's hooks, plugins and MCP servers from running,
/// and `AI_STATUS_LIGHT_IGNORE` tells this app's own hooks to record nothing.
struct ClaudeUsageFetcher {
    private let executableURL: URL?
    private let workingDirectory: URL
    private let timeout: TimeInterval

    init(executableURL: URL?, workingDirectory: URL, timeout: TimeInterval) {
        self.executableURL = executableURL
        self.workingDirectory = workingDirectory
        self.timeout = timeout
    }

    func fetchUsage() async throws -> ClaudeUsageReading {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try run() })
            }
        }
    }

    private func run() throws -> ClaudeUsageReading {
        let fileManager = FileManager.default
        guard let executableURL,
              fileManager.isExecutableFile(atPath: executableURL.path) else {
            throw UsageError.toolNotFound("claude")
        }

        // Files instead of pipes: a chatty child can never block on a full buffer.
        let scratch = fileManager.temporaryDirectory
            .appendingPathComponent("aisl-claude-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: scratch, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: scratch) }
        try fileManager.createDirectory(at: workingDirectory, withIntermediateDirectories: true)

        let outputURL = scratch.appendingPathComponent("stdout")
        let errorURL = scratch.appendingPathComponent("stderr")
        fileManager.createFile(atPath: outputURL.path, contents: nil)
        fileManager.createFile(atPath: errorURL.path, contents: nil)

        var environment = ToolLocator.environment(for: executableURL)
        environment["AI_STATUS_LIGHT_IGNORE"] = "1"

        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-p", "/usage", "--safe-mode", "--no-session-persistence"]
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: outputURL)
        process.standardError = try FileHandle(forWritingTo: errorURL)
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw UsageError.toolNotFound("claude")
        }

        guard finished.wait(timeout: .now() + timeout) == .success else {
            stopProcess(process, finished: finished, gracePeriod: 0)
            throw UsageError.timedOut
        }

        let output = String(decoding: (try? Data(contentsOf: outputURL)) ?? Data(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            let errors = String(decoding: (try? Data(contentsOf: errorURL)) ?? Data(), as: UTF8.self)
            if output.contains("Not logged in") || errors.contains("Not logged in") {
                throw UsageError.notSignedIn
            }
            throw UsageError.processFailed(process.terminationStatus)
        }
        return try ClaudeCLIUsageParser.parse(output, now: Date())
    }
}
