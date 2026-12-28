// Spec: docs/test-specs/official-usage.md
//
// Isolation rules (see the spec): every test works inside its own temporary
// directory, the only "claude" / "codex" executed are fake shell scripts written
// into that directory, HTTP is intercepted with URLProtocol, and nothing here
// reads the real ~/.claude, ~/.codex, Keychain or UserDefaults.standard.
// scripts/verify.sh additionally runs this binary under sandbox-exec.
import Foundation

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

let fileManager = FileManager.default
let projectDirectory = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : fileManager.currentDirectoryPath
)

// MARK: - Sandbox and file helpers

final class Sandbox {
    let directory: URL

    init() throws {
        directory = fileManager.temporaryDirectory
            .appendingPathComponent("aisl-usage-tests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func url(_ path: String) -> URL { directory.appendingPathComponent(path) }

    func folder(_ path: String) throws -> URL {
        let result = url(path)
        try fileManager.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    func script(_ path: String, _ body: String) throws -> URL {
        let result = url(path)
        try fileManager.createDirectory(
            at: result.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try ("#!/bin/sh\n" + body + "\n").write(to: result, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: result.path)
        return result
    }

    func cleanUp() { try? fileManager.removeItem(at: directory) }
}

func withSandbox(_ body: (Sandbox) throws -> Void) throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanUp() }
    try body(sandbox)
}

func withAsyncSandbox(_ body: (Sandbox) async throws -> Void) async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanUp() }
    try await body(sandbox)
}

func quoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func exists(_ url: URL) -> Bool { fileManager.fileExists(atPath: url.path) }
func bytes(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
func text(_ url: URL) -> String { String(decoding: bytes(url), as: UTF8.self) }

func mode(_ url: URL) -> Int {
    var info = stat()
    return stat(url.path, &info) == 0 ? Int(info.st_mode & 0o7777) : -1
}

func isSymlink(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
}

func json(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func jsonData(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

func sameJSON(_ lhs: Any?, _ rhs: Any?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case let (left?, right?): return (left as AnyObject).isEqual(right)
    default: return false
    }
}

struct ProcessResult {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

/// Runs a command string the way Claude Code runs a statusLine: through a shell,
/// with the session JSON on stdin. PATH and HOME are isolated.
func runShell(_ command: String, stdin: Data, in sandbox: Sandbox) throws -> ProcessResult {
    let scratch = try sandbox.folder("run-\(UUID().uuidString)")
    let input = scratch.appendingPathComponent("stdin")
    let output = scratch.appendingPathComponent("stdout")
    let errors = scratch.appendingPathComponent("stderr")
    try stdin.write(to: input)
    fileManager.createFile(atPath: output.path, contents: nil)
    fileManager.createFile(atPath: errors.path, contents: nil)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    process.environment = [
        "PATH": "/usr/bin:/bin",
        "HOME": try sandbox.folder("home").path,
        "TMPDIR": try sandbox.folder("tmp").path + "/"
    ]
    process.currentDirectoryURL = sandbox.directory
    process.standardInput = try FileHandle(forReadingFrom: input)
    process.standardOutput = try FileHandle(forWritingTo: output)
    process.standardError = try FileHandle(forWritingTo: errors)
    try process.run()

    let deadline = Date().addingTimeInterval(10)
    while process.isRunning && Date() < deadline { usleep(10_000) }
    if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
        throw Failure(description: "Command did not finish within 10 s: \(command)")
    }
    let result = ProcessResult(status: process.terminationStatus, stdout: bytes(output), stderr: bytes(errors))
    try fileManager.removeItem(at: scratch)
    return result
}

/// True once the pid is gone AND reaped (a zombie still answers kill(pid, 0)).
func isReaped(pidFile: URL) async throws -> Bool {
    let pid = try unwrap(
        Int32(text(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)),
        "Fake executable never ran (no pid file)"
    )
    for _ in 0..<150 {
        if kill(pid, 0) == -1 && errno == ESRCH { return true }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    kill(pid, SIGKILL)
    return false
}

func requireReaped(_ pidFile: URL, _ message: String) async throws {
    let reaped = try await isReaped(pidFile: pidFile)
    try require(reaped, message)
}

func expectUsageError<T>(
    _ expected: UsageError, _ context: String, _ body: () async throws -> T
) async throws {
    do {
        _ = try await body()
    } catch let error as UsageError {
        try require(error == expected, "\(context): expected \(expected), got \(error)")
        return
    } catch {
        throw Failure(description: "\(context): expected \(expected), got non-UsageError \(error)")
    }
    throw Failure(description: "\(context): expected \(expected), but it succeeded")
}

// MARK: - Dates and fixtures

func date(
    _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int,
    zone: String = "Asia/Taipei"
) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar.date(from: DateComponents(
        year: year, month: month, day: day, hour: hour, minute: minute
    ))!
}

func epoch(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

func window(_ percent: Int, _ resetsAt: Date) -> UsageWindow {
    UsageWindow(percentUsed: percent, resetsAt: resetsAt)
}

let cliNow = date(2026, 12, 28, 16, 14)
let cliSessionReset = date(2026, 12, 28, 19, 50)
let cliWeekReset = date(2027, 1, 2, 21, 0)
let sessionLine = "Current session: 18% used · 1h 24m of 5h · resets Dec 28 at 7:50pm (Asia/Taipei)"
let weekLine = "Current week (all models): 21% used · day 2 of 7 · resets Jan 2, 2027 at 9pm (Asia/Taipei)"
let cliOutput = """
You are currently using your subscription to power your Claude Code usage

\(sessionLine)
\(weekLine)
"""

// MARK: - Statusline parser

func bridgeFile(_ rateLimits: String, capturedAt: String = "1798400000") -> Data {
    Data("{\"captured_at\":\(capturedAt),\"rate_limits\":\(rateLimits)}".utf8)
}

let fullRateLimits = """
{"five_hour":{"used_percentage":23.5,"resets_at":1798463687},\
"seven_day":{"used_percentage":41.2,"resets_at":1799022713}}
"""

func statuslinePositiveControl() throws -> ClaudeUsageReading {
    try unwrap(ClaudeStatuslineParser.parse(bridgeFile(fullRateLimits)), "A full bridge file must parse")
}

func testStatuslineFull() throws {
    let reading = try statuslinePositiveControl()
    try require(reading.fiveHour == window(24, epoch(1798463687)), "five_hour: \(String(describing: reading.fiveHour))")
    try require(reading.weekly == window(41, epoch(1799022713)), "seven_day: \(String(describing: reading.weekly))")
    try require(reading.capturedAt == epoch(1798400000), "captured_at must be kept")
    try require(reading.source == .statusline, "Source must be statusline")
}

func testStatuslineSingleWindow() throws {
    let five = try unwrap(ClaudeStatuslineParser.parse(bridgeFile(
        "{\"five_hour\":{\"used_percentage\":7,\"resets_at\":1798463687}}")), "five_hour only must parse")
    try require(five.fiveHour?.percentUsed == 7 && five.weekly == nil, "Only five_hour expected")
    let week = try unwrap(ClaudeStatuslineParser.parse(bridgeFile(
        "{\"seven_day\":{\"used_percentage\":9,\"resets_at\":1799022713}}")), "seven_day only must parse")
    try require(week.weekly?.percentUsed == 9 && week.fiveHour == nil, "Only seven_day expected")
}

func testStatuslineMissingFields() throws {
    _ = try statuslinePositiveControl()
    for body in [
        "{}",
        "{\"five_hour\":{},\"seven_day\":{}}",
        "{\"five_hour\":{\"used_percentage\":5},\"seven_day\":{\"resets_at\":1799022713}}",
        "null"
    ] {
        try require(ClaudeStatuslineParser.parse(bridgeFile(body)) == nil, "No usable window in \(body)")
    }
    try require(ClaudeStatuslineParser.parse(Data("{}".utf8)) == nil, "Empty object")
    try require(
        ClaudeStatuslineParser.parse(Data("{\"rate_limits\":\(fullRateLimits)}".utf8)) == nil,
        "A file without captured_at has no age and must be rejected"
    )
}

func testStatuslineWrongTypes() throws {
    let good = "{\"used_percentage\":50,\"resets_at\":1799022713}"
    for bad in [
        "{\"used_percentage\":\"23\",\"resets_at\":1798463687}",
        "{\"used_percentage\":true,\"resets_at\":1798463687}",
        "{\"used_percentage\":23,\"resets_at\":\"soon\"}",
        "{\"used_percentage\":null,\"resets_at\":1798463687}",
        "[1,2]", "7"
    ] {
        let reading = try unwrap(
            ClaudeStatuslineParser.parse(bridgeFile("{\"five_hour\":\(bad),\"seven_day\":\(good)}")),
            "A bad five_hour must not discard a good seven_day: \(bad)"
        )
        try require(reading.fiveHour == nil, "Bad five_hour accepted: \(bad)")
        try require(reading.weekly?.percentUsed == 50, "seven_day lost next to: \(bad)")
    }
    try require(ClaudeStatuslineParser.parse(bridgeFile("\"text\"")) == nil, "rate_limits as string")
    try require(
        ClaudeStatuslineParser.parse(bridgeFile(fullRateLimits, capturedAt: "\"now\"")) == nil,
        "captured_at as string"
    )
}

func testStatuslineBrokenJSON() throws {
    _ = try statuslinePositiveControl()
    for data in [Data(), Data("{\"captured_at\":1,".utf8), Data("not json".utf8),
                 Data("[1]".utf8), Data([0xFF, 0x00, 0xFE])] {
        try require(ClaudeStatuslineParser.parse(data) == nil, "Broken input must yield nil: \(data as NSData)")
    }
}

// MARK: - Bridge

let secretSentinels = [
    "SENTINEL_SESSION", "SENTINEL_TRANSCRIPT", "SENTINEL_CWD", "SENTINEL_TOKEN",
    "sk-ant-oat01-SENTINEL", "哨兵專案名稱"
]

func statuslineInput(rateLimits: String? = fullRateLimits) -> Data {
    let limits = rateLimits.map { ",\"rate_limits\":\($0)" } ?? ""
    return Data("""
    {"session_id":"SENTINEL_SESSION","transcript_path":"/x/SENTINEL_TRANSCRIPT.jsonl",
     "cwd":"/x/SENTINEL_CWD","access_token":"sk-ant-oat01-SENTINEL","token":"SENTINEL_TOKEN",
     "workspace":{"project_dir":"哨兵專案名稱 \\"quoted\\" $(SENTINEL_CWD)"},
     "model":{"display_name":"Opus"}\(limits)}

    """.utf8)
}

struct BridgeFixture {
    let settingsURL: URL
    let support: URL
    let bridge: ClaudeStatuslineBridge
}

/// The support directory deliberately contains spaces and an apostrophe.
func makeBridge(_ sandbox: Sandbox, settings: [String: Any]?) throws -> BridgeFixture {
    let settingsURL = try sandbox.folder("claude home").appendingPathComponent("settings.json")
    if let settings { try jsonData(settings).write(to: settingsURL) }
    let support = sandbox.url("App Support/it's here/AI Status Light")
    return BridgeFixture(
        settingsURL: settingsURL,
        support: support,
        bridge: ClaudeStatuslineBridge(settingsURL: settingsURL, supportDirectory: support)
    )
}

func statusLine(_ fixture: BridgeFixture) -> [String: Any]? {
    json(bytes(fixture.settingsURL))?["statusLine"] as? [String: Any]
}

func installedCommand(_ fixture: BridgeFixture) throws -> String {
    let line = try unwrap(statusLine(fixture), "settings.json has no statusLine after install")
    try require(line["type"] as? String == "command", "statusLine.type must be command")
    return try unwrap(line["command"] as? String, "statusLine.command missing")
}

func install(_ fixture: BridgeFixture) throws -> String {
    try fixture.bridge.install()
    try require(fixture.bridge.isInstalled(), "isInstalled() must be true after install()")
    return try installedCommand(fixture)
}

/// A fake pre-existing statusLine: records stdin, prints exact bytes, exits `status`.
func fakeStatusline(_ sandbox: Sandbox, status: Int32 = 0) throws -> (command: String, seen: URL, count: URL) {
    let seen = sandbox.url("seen-stdin")
    let count = sandbox.url("run-count")
    let script = try sandbox.script("original/status line.sh", """
    cat > \(quoted(seen.path))
    echo x >> \(quoted(count.path))
    printf 'A\\000B\\377\\n第二行 ✅\\n\\n  trailing'
    printf 'warn-on-stderr' >&2
    exit \(status)
    """)
    return (quoted(script.path), seen, count)
}

var expectedOriginalStdout: Data {
    var data = Data("A".utf8)
    data.append(0)
    data.append(Data("B".utf8))
    data.append(0xFF)
    data.append(Data("\n第二行 ✅\n\n  trailing".utf8))
    return data
}

func settingsWithOriginal(_ command: String) -> [String: Any] {
    ["statusLine": ["type": "command", "command": command, "padding": 2]]
}

func testBridgePassthrough() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
        try require(!fixture.bridge.isInstalled(), "Not installed yet")
        let command = try install(fixture)
        try require(command != original.command, "The original command must be wrapped")
        try require(exists(fixture.bridge.scriptURL), "scriptURL must exist after install")
        try require(statusLine(fixture)?["padding"] as? Int == 2, "Other statusLine fields must be kept")

        let input = statuslineInput()
        let result = try runShell(command, stdin: input, in: sandbox)
        try require(bytes(original.seen) == input, "Original must receive stdin byte for byte")
        try require(result.stdout == expectedOriginalStdout, "stdout differs: \(result.stdout as NSData)")
        try require(String(decoding: result.stderr, as: UTF8.self) == "warn-on-stderr",
                    "stderr differs: \(String(decoding: result.stderr, as: UTF8.self))")
        try require(result.status == 0, "Exit code \(result.status)")
        try require(exists(fixture.bridge.dataURL), "Bridge must write the data file before exiting")
    }
}

func testBridgeExitCodes() throws {
    for status in [Int32(1), 3, 127, 255] {
        try withSandbox { sandbox in
            let original = try fakeStatusline(sandbox, status: status)
            let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
            let result = try runShell(try install(fixture), stdin: statuslineInput(), in: sandbox)
            try require(result.status == status, "Expected exit \(status), got \(result.status)")
            try require(result.stdout == expectedOriginalStdout, "stdout lost with exit \(status)")
        }
    }
}

func testBridgeBinaryStdin() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
        let command = try install(fixture)
        var binary = Data((0...255).map { UInt8($0) })
        binary.append(Data("\n\n$(touch pwned) `x` 'q' \"d\" \\ %s\n無換行結尾".utf8))
        var large = Data("{\"cwd\":\"".utf8)
        large.append(Data(repeating: UInt8(ascii: "a"), count: 300_000))
        large.append(Data("\"}".utf8))
        for input in [binary, large, Data(), Data("\n\n".utf8)] {
            let result = try runShell(command, stdin: input, in: sandbox)
            try require(bytes(original.seen) == input, "stdin altered for \(input.count) byte input")
            try require(result.stdout == expectedOriginalStdout && result.status == 0, "Passthrough broke")
        }
        try require(!exists(sandbox.url("pwned")), "stdin was evaluated by the shell")
    }
}

func testBridgeStoresOnlyRateLimits() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
        let command = try install(fixture)
        let before = Date().timeIntervalSince1970.rounded(.down)
        _ = try runShell(command, stdin: statuslineInput(), in: sandbox)
        let after = Date().timeIntervalSince1970.rounded(.up)

        let root = try unwrap(json(bytes(fixture.bridge.dataURL)), "Data file is not a JSON object")
        try require(Set(root.keys) == ["captured_at", "rate_limits"], "Unexpected keys: \(root.keys.sorted())")
        let captured = try unwrap(root["captured_at"] as? Double, "captured_at must be a number")
        try require(captured >= before && captured <= after, "captured_at \(captured) is not now")
        try require(
            sameJSON(root["rate_limits"], json(Data(fullRateLimits.utf8))),
            "rate_limits must be stored unchanged"
        )

        // Nothing the bridge leaves behind (support dir, TMPDIR, HOME) may hold other stdin content.
        for folder in [fixture.support, sandbox.url("tmp"), sandbox.url("home")] {
            for case let file as URL in fileManager.enumerator(at: folder, includingPropertiesForKeys: nil)
                ?? FileManager.DirectoryEnumerator() {
                for sentinel in secretSentinels {
                    try require(!text(file).contains(sentinel), "\(sentinel) leaked into \(file.lastPathComponent)")
                }
            }
        }
        try require(ClaudeStatuslineParser.parse(bytes(fixture.bridge.dataURL))?.fiveHour?.percentUsed == 24,
                    "The parser must read what the bridge wrote")
    }
}

func testBridgeNoRateLimitsKeepsOldData() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
        let command = try install(fixture)
        let decoys = [
            statuslineInput(rateLimits: nil),
            Data("{\"workspace\":{\"rate_limits\":\(fullRateLimits)}}".utf8),
            Data("{\"cwd\":\"\\\"rate_limits\\\":{\\\"SENTINEL_CWD\\\":1}\"}".utf8),
            Data("not json SENTINEL_TOKEN".utf8),
            Data("{\"rate_limits\":".utf8)
        ]
        for input in decoys {
            _ = try runShell(command, stdin: input, in: sandbox)
            try require(!exists(fixture.bridge.dataURL), "Created data without top-level rate_limits")
        }
        _ = try runShell(command, stdin: statuslineInput(), in: sandbox)
        let good = bytes(fixture.bridge.dataURL)
        try require(!good.isEmpty, "Data file expected")
        for input in decoys {
            let result = try runShell(command, stdin: input, in: sandbox)
            try require(bytes(fixture.bridge.dataURL) == good, "Good data was clobbered")
            try require(result.stdout == expectedOriginalStdout && result.status == 0, "Passthrough broke")
        }
    }
}

func testBridgeDataPermissions() throws {
    try withSandbox { sandbox in
        let fixture = try makeBridge(sandbox, settings: [:])
        let command = "umask 022; " + (try install(fixture))
        _ = try runShell(command, stdin: statuslineInput(), in: sandbox)
        try require(exists(fixture.bridge.dataURL), "No data file")
        try require(mode(fixture.bridge.dataURL) == 0o600, "Mode \(String(mode(fixture.bridge.dataURL), radix: 8))")
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.bridge.dataURL.path)
        _ = try runShell(command, stdin: statuslineInput(), in: sandbox)
        try require(mode(fixture.bridge.dataURL) == 0o600, "A 0644 file must be tightened on rewrite")
    }
}

func testBridgeWithoutOriginal() throws {
    for settings in [["model": "opus"] as [String: Any], nil] {
        try withSandbox { sandbox in
            let fixture = try makeBridge(sandbox, settings: settings)
            let result = try runShell(try install(fixture), stdin: statuslineInput(), in: sandbox)
            try require(result.status == 0, "Exit \(result.status)")
            try require(result.stdout.isEmpty, "Without an original statusLine the bridge must print nothing")
            try require(exists(fixture.bridge.dataURL), "Data file expected")

            try fixture.bridge.uninstall()
            try require(!fixture.bridge.isInstalled(), "Still installed")
            try require(statusLine(fixture) == nil, "statusLine must be removed, not left behind")
            if settings != nil {
                try require(json(bytes(fixture.settingsURL))?["model"] as? String == "opus", "model key lost")
            }
        }
    }
}

func testBridgeReinstall() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let settings = settingsWithOriginal(original.command)
        let fixture = try makeBridge(sandbox, settings: settings)
        let first = try install(fixture)
        try fixture.bridge.install()
        let relaunched = ClaudeStatuslineBridge(settingsURL: fixture.settingsURL, supportDirectory: fixture.support)
        try require(relaunched.isInstalled(), "A new instance must detect the installation")
        try relaunched.install()
        try require(try installedCommand(fixture) == first, "Reinstall changed the command")

        _ = try runShell(first, stdin: statuslineInput(), in: sandbox)
        try require(text(original.count) == "x\n", "Original ran more than once: \(text(original.count))")

        try relaunched.uninstall()
        try require(sameJSON(statusLine(fixture), settings["statusLine"]), "Original statusLine not restored")
    }
}

func testBridgeUninstallRestores() throws {
    try withSandbox { sandbox in
        let original: [String: Any] = ["statusLine": [
            "type": "command", "command": "printf '%s' \"a b\"", "padding": 0, "refreshInterval": 5
        ], "model": "opus"]
        let fixture = try makeBridge(sandbox, settings: original)
        _ = try install(fixture)
        try fixture.bridge.uninstall()
        try require(!fixture.bridge.isInstalled(), "Still installed")
        try require(sameJSON(json(bytes(fixture.settingsURL)), original), "Settings not restored: \(text(fixture.settingsURL))")
        try fixture.bridge.uninstall()
        try require(sameJSON(json(bytes(fixture.settingsURL)), original), "Second uninstall changed settings")
    }
}

func testBridgeUninstallKeepsUserReplacement() throws {
    try withSandbox { sandbox in
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal("printf old"))
        _ = try install(fixture)
        let replacement: [String: Any] = ["statusLine": ["type": "command", "command": "printf new"]]
        try jsonData(replacement).write(to: fixture.settingsURL)
        try require(!fixture.bridge.isInstalled(), "User replaced the statusLine: not installed")
        try fixture.bridge.uninstall()
        try require(sameJSON(json(bytes(fixture.settingsURL)), replacement), "Uninstall overwrote the user's statusLine")
        let command = try install(fixture)
        let result = try runShell(command, stdin: statuslineInput(), in: sandbox)
        try require(String(decoding: result.stdout, as: UTF8.self) == "new", "Must wrap the new command")
    }
}

func testBridgeInvalidSettings() throws {
    try withSandbox { sandbox in
        _ = try install(try makeBridge(sandbox, settings: [:]))  // positive control
    }
    for broken in ["{ \"hooks\": ", "{\"a\":1,} // comment", "[1,2]", "",
                   "{\"statusLine\":\"not an object\"}"] {
        try withSandbox { sandbox in
            let fixture = try makeBridge(sandbox, settings: nil)
            try Data(broken.utf8).write(to: fixture.settingsURL)
            var threw = false
            do { try fixture.bridge.install() } catch { threw = true }
            try require(threw, "install() must throw for: \(broken)")
            try require(bytes(fixture.settingsURL) == Data(broken.utf8), "Bytes changed for: \(broken)")
            try require(!fixture.bridge.isInstalled(), "Reported installed for: \(broken)")
            try require(!exists(fixture.bridge.scriptURL), "Script left behind for: \(broken)")
            _ = try? fixture.bridge.uninstall()
            try require(bytes(fixture.settingsURL) == Data(broken.utf8), "uninstall changed: \(broken)")
        }
    }
}

func testBridgeKeepsOtherKeys() throws {
    try withSandbox { sandbox in
        let others: [String: Any] = [
            "hooks": ["Stop": [["matcher": "", "hooks": [["type": "command", "command": "echo 'done' && true"]]]]],
            "permissions": ["allow": ["Bash(ls:*)"]],
            "env": ["FOO": "/a/b 中文"],
            "cleanupPeriodDays": 30,
            "includeCoAuthoredBy": false
        ]
        let fixture = try makeBridge(sandbox, settings: others)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.settingsURL.path)
        _ = try install(fixture)
        var installed = try unwrap(json(bytes(fixture.settingsURL)), "Invalid JSON after install")
        installed["statusLine"] = nil
        try require(sameJSON(installed, others), "Other keys changed on install")
        try require(mode(fixture.settingsURL) == 0o600, "settings.json mode changed")
        try fixture.bridge.uninstall()
        try require(sameJSON(json(bytes(fixture.settingsURL)), others), "Other keys changed on uninstall")
    }
}

func testBridgeSymlinkedSettings() throws {
    try withSandbox { sandbox in
        let real = try sandbox.folder("dotfiles").appendingPathComponent("claude.json")
        try jsonData(["model": "opus"]).write(to: real)
        let fixture = try makeBridge(sandbox, settings: nil)
        try fileManager.createSymbolicLink(at: fixture.settingsURL, withDestinationURL: real)
        _ = try install(fixture)
        try require(isSymlink(fixture.settingsURL), "settings.json symlink was replaced by a regular file")
        try require(json(bytes(real))?["statusLine"] != nil, "Link target was not updated")
    }
}

func testBridgeComplexCommand() throws {
    try withSandbox { sandbox in
        let script = try sandbox.script("my tools/it's a \"line\".sh", "cat >/dev/null; printf '[%s]' \"$@\"")
        let commands = [
            "\(quoted(script.path)) 'one two' \"three 'four'\" five\\ six",
            "input=$(cat); printf '%s' \"$input\" | tr -d '\\n' | wc -c | tr -d ' '; printf ' %s' \"$HOME\" 'a\\nb' \"x`echo y`\""
        ]
        for command in commands {
            let input = statuslineInput()
            let expected = try runShell(command, stdin: input, in: sandbox)
            try require(expected.status == 0 && !expected.stdout.isEmpty, "Test command is broken: \(command)")
            let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(command))
            let actual = try runShell(try install(fixture), stdin: input, in: sandbox)
            try require(actual.stdout == expected.stdout && actual.status == expected.status,
                        "Wrapped output differs: \(String(decoding: actual.stdout, as: UTF8.self))")
            try fixture.bridge.uninstall()
            try require(statusLine(fixture)?["command"] as? String == command, "Command not restored verbatim")
        }
    }
}

// MARK: - CLI parser

func parseCLI(_ output: String, now: Date = cliNow) throws -> ClaudeUsageReading {
    try ClaudeCLIUsageParser.parse(output, now: now)
}

func testCLIRealOutput() throws {
    let reading = try parseCLI(cliOutput)
    try require(reading.fiveHour == window(18, cliSessionReset), "session: \(String(describing: reading.fiveHour))")
    try require(reading.weekly == window(21, cliWeekReset), "week: \(String(describing: reading.weekly))")
    try require(reading.source == .claudeCLI, "Source must be claudeCLI")
    try require(reading.capturedAt == cliNow, "capturedAt must be the injected now")
}

func testCLINoiseLines() throws {
    let noisy = """
    Warning: 99% used of disk space · resets never
    [hook] SessionStart: Current directory ok
    \(cliOutput)
    Current week (Opus): 77% used · day 2 of 7 · resets Jan 2, 2027 at 9pm (Asia/Taipei)
    SessionEnd hook [cleanup.sh] failed: exit 1
    """
    let reading = try parseCLI(noisy.replacingOccurrences(of: "\n", with: "\r\n"))
    try require(reading.fiveHour == window(18, cliSessionReset), "session with noise")
    try require(reading.weekly == window(21, cliWeekReset), "week must be the all-models line")
}

func testCLITimeZone() throws {
    let zone = "America/Los_Angeles"
    let reading = try parseCLI("""
    Current session: 0% used · resets Dec 28 at 12am (\(zone))
    Current week (all models): 100% used · resets Dec 30 at 12:05pm (\(zone))
    """, now: date(2026, 12, 27, 23, 0, zone: zone))
    try require(reading.fiveHour == window(0, date(2026, 12, 28, 0, 0, zone: zone)), "12am")
    try require(reading.weekly == window(100, date(2026, 12, 30, 12, 5, zone: zone)), "12:05pm")
}

func testCLIYearRollover() throws {
    let now = date(2026, 12, 31, 22, 0)
    let reading = try parseCLI("""
    Current session: 5% used · resets Jan 1 at 1am (Asia/Taipei)
    Current week (all models): 6% used · resets Jan 2, 2027 at 9pm (Asia/Taipei)
    """, now: now)
    try require(reading.fiveHour?.resetsAt == date(2027, 1, 1, 1, 0), "Year-less Jan date must be next year")
    try require(reading.weekly?.resetsAt == cliWeekReset, "Explicit year")
    let justPassed = try parseCLI(
        "Current session: 5% used · resets Dec 31 at 11:59pm (Asia/Taipei)",
        now: date(2027, 1, 1, 0, 1))
    try require(justPassed.fiveHour?.resetsAt == date(2026, 12, 31, 23, 59),
                "A just-passed year-less date must not jump a year ahead")
}

func testCLIMissingWindow() throws {
    let noWeek = try parseCLI("noise\n\(sessionLine)\n")
    try require(noWeek.fiveHour?.percentUsed == 18 && noWeek.weekly == nil, "session only")
    let noSession = try parseCLI(weekLine)
    try require(noSession.weekly?.percentUsed == 21 && noSession.fiveHour == nil, "week only")
}

func testCLIUnrecognized() async throws {
    for output in ["", "hello world", "You are currently using your subscription",
                   "Current session: lots used · resets soon",
                   "Current session: 18% used · resets Foo 99 at 25pm (Mars/Base)"] {
        try await expectUsageError(.unrecognizedOutput, "'\(output)'") { try parseCLI(output) }
    }
}

func testCLINotSignedIn() async throws {
    try await expectUsageError(.notSignedIn, "not logged in text") {
        try parseCLI("Not logged in · Please run /login")
    }
}

// MARK: - Accumulator / merge rules

let t0 = epoch(1_798_400_000)
func minutes(_ value: Double) -> Date { t0.addingTimeInterval(value * 60) }
let fiveReset = minutes(180)
let weekReset = minutes(3 * 24 * 60)

func reading(
    five: UsageWindow?, week: UsageWindow?, at: Double, source: UsageSource = .statusline
) -> ClaudeUsageReading {
    ClaudeUsageReading(fiveHour: five, weekly: week, capturedAt: minutes(at), source: source)
}

/// Seeds 40% / 50% from `seedSource`, applies one more reading, returns the result.
func merged(_ next: ClaudeUsageReading, seedSource: UsageSource = .statusline) throws -> ClaudeUsage {
    var accumulator = ClaudeUsageAccumulator()
    accumulator.apply(reading(five: window(40, fiveReset), week: window(50, weekReset), at: 0, source: seedSource))
    accumulator.apply(next)
    return try unwrap(accumulator.usage, "usage must exist once both windows were seen")
}

func expect(_ usage: ClaudeUsage, _ five: UsageWindow, _ week: UsageWindow, _ at: Double, _ source: UsageSource) throws {
    try require(usage.fiveHour == five, "fiveHour \(usage.fiveHour), expected \(five)")
    try require(usage.weekly == week, "weekly \(usage.weekly), expected \(week)")
    try require(usage.fetchedAt == minutes(at), "fetchedAt \(usage.fetchedAt), expected t+\(at)m")
    try require(usage.source == source, "source \(usage.source), expected \(source)")
}

func testMergeNeedsBothWindows() throws {
    var accumulator = ClaudeUsageAccumulator()
    try require(accumulator.usage == nil, "Empty")
    accumulator.apply(reading(five: window(10, fiveReset), week: nil, at: 0))
    try require(accumulator.usage == nil, "One window is not enough")
    accumulator.apply(reading(five: nil, week: window(20, weekReset), at: 1, source: .claudeCLI))
    try expect(try unwrap(accumulator.usage, "Two partial readings must combine"),
               window(10, fiveReset), window(20, weekReset), 1, .claudeCLI)
}

func testMergeNewerHigher() throws {
    try expect(try merged(reading(five: window(45, fiveReset), week: window(55, weekReset), at: 5)),
               window(45, fiveReset), window(55, weekReset), 5, .statusline)
    try expect(try merged(reading(five: window(40, fiveReset), week: window(50, weekReset), at: 5)),
               window(40, fiveReset), window(50, weekReset), 5, .statusline)
}

func testMergeOlderReadingIgnored() throws {
    for source in [UsageSource.statusline, .claudeCLI] {
        try expect(try merged(reading(five: window(90, fiveReset), week: window(90, weekReset), at: -5, source: source)),
                   window(40, fiveReset), window(50, weekReset), 0, .statusline)
    }
}

func testMergeStatuslineOlderWindow() throws {
    let oldFive = fiveReset.addingTimeInterval(-5 * 3600)
    let oldWeek = weekReset.addingTimeInterval(-7 * 86400)
    try expect(try merged(reading(five: window(99, oldFive), week: window(99, oldWeek), at: 5)),
               window(40, fiveReset), window(50, weekReset), 0, .statusline)
    let justOutside = fiveReset.addingTimeInterval(-301)
    try expect(try merged(reading(five: window(99, justOutside), week: nil, at: 5)),
               window(40, fiveReset), window(50, weekReset), 0, .statusline)
}

func testMergeStatuslineSameWindowLower() throws {
    for offset in [-300.0, -1, 0, 1, 300] {
        let usage = try merged(reading(
            five: window(39, fiveReset.addingTimeInterval(offset)),
            week: window(49, weekReset.addingTimeInterval(offset)), at: 5), seedSource: .claudeCLI)
        try expect(usage, window(40, fiveReset), window(50, weekReset), 0, .claudeCLI)
    }
}

func testMergeStatuslineNewerWindowLower() throws {
    let nextFive = fiveReset.addingTimeInterval(301)
    let nextWeek = weekReset.addingTimeInterval(7 * 86400)
    try expect(try merged(reading(five: window(1, nextFive), week: window(2, nextWeek), at: 5)),
               window(1, nextFive), window(2, nextWeek), 5, .statusline)
}

func testMergeCLIOverrides() throws {
    let oldFive = fiveReset.addingTimeInterval(-5 * 3600)
    try expect(try merged(reading(five: window(3, fiveReset), week: window(4, weekReset), at: 5, source: .claudeCLI)),
               window(3, fiveReset), window(4, weekReset), 5, .claudeCLI)
    try expect(try merged(reading(five: window(3, oldFive), week: window(4, weekReset), at: 5, source: .claudeCLI)),
               window(3, oldFive), window(4, weekReset), 5, .claudeCLI)
}

func testMergeSingleWindow() throws {
    try expect(try merged(reading(five: window(60, fiveReset), week: nil, at: 5)),
               window(60, fiveReset), window(50, weekReset), 5, .statusline)
    try expect(try merged(reading(five: nil, week: window(70, weekReset), at: 5, source: .claudeCLI)),
               window(40, fiveReset), window(70, weekReset), 5, .claudeCLI)
    try expect(try merged(reading(five: nil, week: nil, at: 5)),
               window(40, fiveReset), window(50, weekReset), 0, .statusline)
}

func testMergePerWindow() throws {
    try expect(try merged(reading(five: window(39, fiveReset), week: window(51, weekReset), at: 5)),
               window(40, fiveReset), window(51, weekReset), 5, .statusline)
}

// MARK: - Policy

func shouldRun(captured: Double?, attempted: Double?, manual: Bool = false) -> Bool {
    ClaudeUsagePolicy.shouldRunCLI(
        statuslineCapturedAt: captured.map { t0.addingTimeInterval(-$0) },
        lastCLIAttempt: attempted.map { t0.addingTimeInterval(-$0) },
        now: t0, manual: manual
    )
}

func testPolicyNoData() throws {
    try require(shouldRun(captured: nil, attempted: nil), "No data at all must run the CLI")
}

func testPolicyStatuslineBoundary() throws {
    try require(shouldRun(captured: 601, attempted: nil), "601 s old statusline is expired")
    try require(!shouldRun(captured: 0, attempted: nil), "Fresh statusline: no CLI")
    try require(!shouldRun(captured: 599, attempted: nil), "599 s: no CLI")
    try require(!shouldRun(captured: 600, attempted: nil), "Exactly 10 minutes is still valid")
    try require(!shouldRun(captured: 0, attempted: 3600), "Fresh statusline wins over an old attempt")
}

func testPolicyAttemptBoundary() throws {
    try require(shouldRun(captured: nil, attempted: 900), "Exactly 15 minutes is allowed")
    try require(shouldRun(captured: 3600, attempted: 901), "901 s")
    try require(!shouldRun(captured: nil, attempted: 899), "899 s is too soon")
    try require(!shouldRun(captured: nil, attempted: 0), "Immediately again")
    try require(!shouldRun(captured: 3600, attempted: 60), "Expired statusline does not bypass the interval")
}

func testPolicyManual() throws {
    try require(shouldRun(captured: nil, attempted: 1, manual: true), "Manual ignores the 15 min interval")
    try require(shouldRun(captured: 1, attempted: 1, manual: true), "Manual also ignores a fresh statusline")
}

// MARK: - Claude fetcher

func fakeClaude(_ sandbox: Sandbox, _ body: String) throws -> URL {
    try sandbox.script("bin/claude", """
    echo $$ > \(quoted(sandbox.url("claude.pid").path))
    printf '%s\\n' "$@" > \(quoted(sandbox.url("claude.args").path))
    pwd -P > \(quoted(sandbox.url("claude.cwd").path))
    \(body)
    """)
}

func claudeFetcher(_ sandbox: Sandbox, _ executable: URL?, timeout: TimeInterval = 10) throws -> ClaudeUsageFetcher {
    ClaudeUsageFetcher(executableURL: executable, workingDirectory: try sandbox.folder("work"), timeout: timeout)
}

let printUsage = "cat <<'USAGE'\nWarning: hook noise\n\(cliOutput)\nUSAGE"

func testClaudeFetcherSuccess() async throws {
    try await withAsyncSandbox { sandbox in
        let executable = try fakeClaude(sandbox, "cat >/dev/null\n\(printUsage)")
        let before = Date()
        let result = try await claudeFetcher(sandbox, executable).fetchUsage()
        try require(result.fiveHour?.percentUsed == 18 && result.weekly?.percentUsed == 21, "Wrong numbers")
        try require(result.source == .claudeCLI, "source")
        try require(result.capturedAt >= before.addingTimeInterval(-1) && result.capturedAt <= Date(), "capturedAt")
        try require(
            text(sandbox.url("claude.args")) == "-p\n/usage\n--safe-mode\n--no-session-persistence\n",
            "Arguments: \(text(sandbox.url("claude.args")))"
        )
        let cwd = text(sandbox.url("claude.cwd")).trimmingCharacters(in: .newlines)
        try require(cwd.hasSuffix("\(sandbox.directory.lastPathComponent)/work"), "cwd: \(cwd)")
    }
}

func testClaudeFetcherTimeout() async throws {
    for trap in ["", "trap '' TERM\n"] {
        try await withAsyncSandbox { sandbox in
            let executable = try fakeClaude(sandbox, "\(trap)exec /bin/sleep 30")
            let start = Date()
            try await expectUsageError(.timedOut, "hung claude") {
                try await claudeFetcher(sandbox, executable, timeout: 1).fetchUsage()
            }
            try require(Date().timeIntervalSince(start) < 8, "Timeout took too long")
            try await requireReaped(sandbox.url("claude.pid"), "Child left running or zombie")
        }
    }
}

func testClaudeFetcherNotFound() async throws {
    try await withAsyncSandbox { sandbox in
        for executable in [nil, sandbox.url("bin/claude")] {
            try await expectUsageError(.toolNotFound("claude"), "missing \(String(describing: executable))") {
                try await claudeFetcher(sandbox, executable).fetchUsage()
            }
        }
    }
}

func testClaudeFetcherExitCode() async throws {
    try await withAsyncSandbox { sandbox in
        let executable = try fakeClaude(sandbox, "echo boom >&2; exit 7")
        try await expectUsageError(.processFailed(7), "exit 7") {
            try await claudeFetcher(sandbox, executable).fetchUsage()
        }
    }
}

func testClaudeFetcherNotSignedIn() async throws {
    for body in ["echo 'Not logged in · Please run /login'; exit 1",
                 "echo 'Not logged in · Please run /login' >&2; exit 1",
                 "echo 'Not logged in · Please run /login'"] {
        try await withAsyncSandbox { sandbox in
            let executable = try fakeClaude(sandbox, body)
            try await expectUsageError(.notSignedIn, body) {
                try await claudeFetcher(sandbox, executable).fetchUsage()
            }
        }
    }
}

func testClaudeFetcherUnrecognizedAndLargeStderr() async throws {
    try await withAsyncSandbox { sandbox in
        let garbage = try fakeClaude(sandbox, "echo 'something else entirely'")
        try await expectUsageError(.unrecognizedOutput, "garbage") {
            try await claudeFetcher(sandbox, garbage).fetchUsage()
        }
        let chatty = try fakeClaude(sandbox, "/usr/bin/head -c 400000 /dev/zero >&2\n\(printUsage)")
        let result = try await claudeFetcher(sandbox, chatty).fetchUsage()
        try require(result.fiveHour?.percentUsed == 18, "Large stderr must not deadlock the fetcher")
    }
}

/// hooks-state contract: hook.sh records no event when AI_STATUS_LIGHT_IGNORE
/// is non-empty, so a usage query is not logged as a conversation.
func testClaudeFetcherSetsIgnoreVariable() async throws {
    try await withAsyncSandbox { sandbox in
        unsetenv("AI_STATUS_LIGHT_IGNORE")  // inheritance must not make this pass
        let seen = sandbox.url("claude.env")
        let executable = try fakeClaude(
            sandbox, "printf '%s' \"$AI_STATUS_LIGHT_IGNORE\" > \(quoted(seen.path))\n\(printUsage)")
        _ = try await claudeFetcher(sandbox, executable).fetchUsage()
        try require(!text(seen).isEmpty, "claude must receive a non-empty AI_STATUS_LIGHT_IGNORE")
    }
}

// MARK: - Codex app-server client

let notification = #"printf '%s\n' '{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":1}}}}'"#

func codexWindow(_ percent: Int, _ duration: Int, _ reset: Int) -> [String: Any] {
    ["usedPercent": percent, "windowDurationMins": duration, "resetsAt": reset]
}

func rateLimitsResult(_ primary: Any, _ secondary: Any) -> [String: Any] {
    ["rateLimits": ["limitId": "codex", "primary": primary, "secondary": secondary, "planType": "plus"],
     "rateLimitsByLimitId": [String: Any]()]
}

let measuredResult = #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1798463687},"secondary":{"usedPercent":5,"windowDurationMins":10080,"resetsAt":1799022713},"planType":"plus"},"rateLimitsByLimitId":{}}"#

let initializeReply = #"printf '{"id":%s,"result":{"userAgent":"fake"}}\n' "$id""#
let readReply = "printf '{\"id\":%s,\"result\":%s}\\n' \"$id\" '\(measuredResult)'"

/// A line-delimited JSON-RPC server in sh. It answers the read request only
/// after `initialize` and `initialized` arrived.
func fakeCodex(_ sandbox: Sandbox, onInitialize: String = initializeReply, onRead: String = readReply) throws -> URL {
    let log = quoted(sandbox.url("codex.in").path)
    return try sandbox.script("bin/codex", """
    echo $$ > \(quoted(sandbox.url("codex.pid").path))
    printf '%s\\n' "$@" > \(quoted(sandbox.url("codex.args").path))
    state=new
    while IFS= read -r line; do
      printf '%s\\n' "$line" >> \(log)
      msg=$(printf '%s' "$line" | /usr/bin/sed 's#\\\\/#/#g')
      id=$(printf '%s' "$msg" | /usr/bin/sed -n 's/.*"id"[[:space:]]*:[[:space:]]*\\([0-9][0-9]*\\).*/\\1/p')
      case "$msg" in
        *'"initialized"'*) [ "$state" = init ] && state=ready ;;
        *'"initialize"'*)
          state=init
          \(onInitialize)
          ;;
        *'"account/rateLimits/read"'*)
          if [ "$state" = ready ]; then
            \(onRead)
          else
            printf '{"id":%s,"error":{"code":-32600,"message":"Not initialized"}}\\n' "$id"
          fi
          ;;
      esac
    done
    """)
}

func codexClient(_ executable: URL?, timeout: TimeInterval = 10) -> CodexAppServerClient {
    CodexAppServerClient(executableURL: executable, timeout: timeout)
}

func expectMeasured(_ usage: ChatGPTUsage) throws {
    try require(usage.fiveHour == window(0, epoch(1798463687)), "fiveHour \(usage.fiveHour)")
    try require(usage.weekly == window(5, epoch(1799022713)), "weekly \(usage.weekly)")
    try require(usage.source == .codexAppServer, "source \(usage.source)")
}

func testCodexMessageOrder() async throws {
    try await withAsyncSandbox { sandbox in
        try expectMeasured(try await codexClient(try fakeCodex(sandbox)).fetchUsage())
        try require(text(sandbox.url("codex.args")) == "app-server\n", "args: \(text(sandbox.url("codex.args")))")
        let lines = text(sandbox.url("codex.in")).split(separator: "\n")
        let messages = lines.compactMap { json(Data($0.utf8)) }
        try require(messages.count == lines.count, "Every line must be one JSON object")
        try require(
            messages.map { $0["method"] as? String }
                == ["initialize", "initialized", "account/rateLimits/read"],
            "Order: \(messages.map { $0["method"] as? String ?? "?" })"
        )
        let client = (messages[0]["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        try require(client?["name"] is String && client?["version"] is String, "initialize needs clientInfo")
        try require(messages[0]["id"] != nil && messages[2]["id"] != nil, "Requests need ids")
        try require(messages[1]["id"] == nil, "initialized is a notification: no id")
        try await requireReaped(sandbox.url("codex.pid"), "app-server left running after success")
    }
}

func testCodexInterleavedNotifications() async throws {
    try await withAsyncSandbox { sandbox in
        let half = measuredResult.count / 2
        let executable = try fakeCodex(
            sandbox,
            onInitialize: "\(notification)\n\(initializeReply)\n\(notification)",
            onRead: """
            \(notification)
            printf '{"id":9999,"result":{}}\\n'
            printf 'plain log line\\n'
            printf 'stderr noise\\n' >&2
            printf '{"id":%s,"result":%s' "$id" '\(measuredResult.prefix(half))'
            /bin/sleep 0.2
            printf '%s}\\n' '\(measuredResult.dropFirst(half))'
            \(notification)
            """
        )
        try expectMeasured(try await codexClient(executable).fetchUsage())
    }
}

func testCodexKillsLingeringServer() async throws {
    try await withAsyncSandbox { sandbox in
        let executable = try fakeCodex(sandbox, onRead: "\(readReply)\nexec /bin/sleep 30")
        let start = Date()
        try expectMeasured(try await codexClient(executable).fetchUsage())
        try require(Date().timeIntervalSince(start) < 8, "Must return as soon as the reply arrives")
        try await requireReaped(sandbox.url("codex.pid"), "Server that ignores EOF must be killed")
    }
}

func parse(_ result: [String: Any]) throws -> ChatGPTUsage {
    try CodexAppServerClient.parseRateLimits(result, now: t0)
}

func testCodexParseMeasured() throws {
    try expectMeasured(try parse(try unwrap(json(Data(measuredResult.utf8)), "fixture")))
    try require(try parse(try unwrap(json(Data(measuredResult.utf8)), "fixture")).fetchedAt == t0, "fetchedAt = now")
}

func testCodexParseSwapped() throws {
    let usage = try parse(rateLimitsResult(codexWindow(61, 10080, 2000), codexWindow(12, 300, 1000)))
    try require(usage.fiveHour == window(12, epoch(1000)), "fiveHour must follow duration, not position")
    try require(usage.weekly == window(61, epoch(2000)), "weekly must follow duration")
}

func testCodexParseMissingWindow() throws {
    let noWeek = try parse(rateLimitsResult(codexWindow(12, 300, 1000), NSNull()))
    try require(noWeek.fiveHour == window(12, epoch(1000)), "fiveHour")
    try require(noWeek.weekly == window(0, t0), "Missing weekly = 0%, resetsAt = now")
    var limits: [String: Any] = ["secondary": codexWindow(34, 10080, 2000)]
    let noFive = try parse(["rateLimits": limits])
    try require(noFive.weekly == window(34, epoch(2000)) && noFive.fiveHour == window(0, t0), "Missing 5h")
    limits = ["primary": ["usedPercent": 8, "windowDurationMins": 300]]
    try require(try parse(["rateLimits": limits]).fiveHour == window(8, t0), "Missing resetsAt = now")
}

func testCodexParseUnknownDuration() async throws {
    let usage = try parse(rateLimitsResult(codexWindow(88, 60, 5000), codexWindow(34, 10080, 2000)))
    try require(usage.weekly == window(34, epoch(2000)), "weekly")
    try require(usage.fiveHour == window(0, t0), "A 60 min window must not be shown as the 5 h window")
    for result in [
        rateLimitsResult(codexWindow(1, 60, 1), codexWindow(2, 43200, 2)),
        rateLimitsResult(NSNull(), NSNull()),
        ["rateLimits": "nope"], [:]
    ] as [[String: Any]] {
        try await expectUsageError(.unrecognizedOutput, "\(result)") { try parse(result) }
    }
}

func testCodexErrorResponse() async throws {
    try await withAsyncSandbox { sandbox in
        let auth = try fakeCodex(sandbox, onRead:
            #"printf '{"id":%s,"error":{"code":-32600,"message":"codex account authentication required to read rate limits"}}\n' "$id""#)
        try await expectUsageError(.notSignedIn, "auth error") { try await codexClient(auth).fetchUsage() }
    }
    for body in [true, false] {
        try await withAsyncSandbox { sandbox in
            let error = #"printf '{"id":%s,"error":{"code":-32603,"message":"internal error"}}\n' "$id""#
            let executable = body
                ? try fakeCodex(sandbox, onRead: error)
                : try fakeCodex(sandbox, onInitialize: error)
            do {
                _ = try await codexClient(executable).fetchUsage()
                throw Failure(description: "A JSON-RPC error must throw")
            } catch let error as UsageError {
                try require(error != .notSignedIn && error != .timedOut, "Internal error reported as \(error)")
            }
            try await requireReaped(sandbox.url("codex.pid"), "Child left after error")
        }
    }
}

func testCodexTimeout() async throws {
    for trap in ["", "trap '' TERM; "] {
        try await withAsyncSandbox { sandbox in
            let executable = try fakeCodex(sandbox, onRead: "\(trap)\(notification)\nexec /bin/sleep 30")
            let start = Date()
            try await expectUsageError(.timedOut, "silent app-server") {
                try await codexClient(executable, timeout: 1).fetchUsage()
            }
            try require(Date().timeIntervalSince(start) < 8, "Timeout took too long")
            try await requireReaped(sandbox.url("codex.pid"), "Child left running or zombie")
        }
    }
}

func testCodexNotFoundAndEarlyExit() async throws {
    try await withAsyncSandbox { sandbox in
        for executable in [nil, sandbox.url("bin/nothing")] {
            try await expectUsageError(.toolNotFound("codex"), "missing") {
                try await codexClient(executable).fetchUsage()
            }
        }
        let dies = try sandbox.script("bin/codex", "exit 3")
        for _ in 0..<5 {  // also guards against SIGPIPE killing the app
            try await expectUsageError(.processFailed(3), "early exit") {
                try await codexClient(dies).fetchUsage()
            }
        }
    }
}

// MARK: - ChatGPTUsageFetcher (wham fallback, no network)

final class StubProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data)?)?
    static var requests: [URLRequest] = []
    static var failure = URLError(.notConnectedToInternet)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.append(request)
        guard let (status, data) = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: Self.failure)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

let fakeToken = "FAKE-TOKEN-SENTINEL"
let whamBody = Data(#"{"rate_limit":{"primary_window":{"used_percent":33,"reset_after_seconds":600},"secondary_window":{"used_percent":44,"reset_after_seconds":7200}}}"#.utf8)

func chatGPTFetcher(
    _ sandbox: Sandbox, appServer: CodexAppServerClient?, auth: Bool = true,
    handler: ((URLRequest) -> (Int, Data)?)?
) throws -> ChatGPTUsageFetcher {
    let home = try sandbox.folder("fake-home-\(UUID().uuidString)")
    if auth {
        let codex = home.appendingPathComponent(".codex")
        try fileManager.createDirectory(at: codex, withIntermediateDirectories: true)
        try jsonData(["tokens": ["access_token": fakeToken, "account_id": "fake-account"]])
            .write(to: codex.appendingPathComponent("auth.json"))
    }
    StubProtocol.handler = handler
    StubProtocol.requests = []
    StubProtocol.failure = URLError(.notConnectedToInternet)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return ChatGPTUsageFetcher(
        homeDirectory: home, session: URLSession(configuration: configuration), appServer: appServer
    )
}

func testChatGPTPrefersAppServer() async throws {
    try await withAsyncSandbox { sandbox in
        let fetcher = try chatGPTFetcher(sandbox, appServer: codexClient(try fakeCodex(sandbox))) { _ in (200, whamBody) }
        try expectMeasured(try await fetcher.fetchUsage())
        try require(StubProtocol.requests.isEmpty, "wham must not be called when app-server works")
    }
}

func testChatGPTFallsBackToWham() async throws {
    try await withAsyncSandbox { sandbox in
        let broken: [CodexAppServerClient?] = [
            codexClient(try sandbox.script("bin/broken", "exit 1")),
            codexClient(sandbox.url("bin/missing")),
            codexClient(try fakeCodex(sandbox, onRead: "exec /bin/sleep 30"), timeout: 1),
            nil
        ]
        for appServer in broken {
            let fetcher = try chatGPTFetcher(sandbox, appServer: appServer) { _ in (200, whamBody) }
            let usage = try await fetcher.fetchUsage()
            try require(usage.fiveHour.percentUsed == 33 && usage.weekly.percentUsed == 44, "wham values")
            try require(usage.source == .whamAPI, "source \(usage.source)")
            let request = try unwrap(StubProtocol.requests.first, "No wham request")
            try require(request.url?.absoluteString == "https://chatgpt.com/backend-api/wham/usage", "URL")
            try require(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(fakeToken)", "auth header")
            try require(request.value(forHTTPHeaderField: "chatgpt-account-id") == "fake-account", "account header")
        }
        let idle = try chatGPTFetcher(sandbox, appServer: nil) { _ in (200, Data("{}".utf8)) }
        let usage = try await idle.fetchUsage()
        try require(usage.fiveHour.percentUsed == 0 && usage.weekly.percentUsed == 0, "Idle account stays 0%")
    }
}

func testChatGPTErrorsByCause() async throws {
    try await withAsyncSandbox { sandbox in
        let cases: [(UsageError, Int, Data)] = [
            (.notSignedIn, 401, Data()), (.notSignedIn, 403, Data()),
            (.httpStatus(429), 429, Data()), (.httpStatus(500), 500, Data()),
            (.unrecognizedOutput, 200, Data("<html>".utf8))
        ]
        for (expected, status, body) in cases {
            let fetcher = try chatGPTFetcher(sandbox, appServer: nil) { _ in (status, body) }
            try await expectUsageError(expected, "HTTP \(status)") { try await fetcher.fetchUsage() }
        }
        let offline = try chatGPTFetcher(sandbox, appServer: nil, handler: nil)
        try await expectUsageError(.network, "offline") { try await offline.fetchUsage() }
        let slow = try chatGPTFetcher(sandbox, appServer: nil, handler: nil)
        StubProtocol.failure = URLError(.timedOut)
        try await expectUsageError(.timedOut, "URL timeout") { try await slow.fetchUsage() }
        let noAuth = try chatGPTFetcher(sandbox, appServer: nil, auth: false) { _ in (200, whamBody) }
        try await expectUsageError(.notSignedIn, "no auth.json") { try await noAuth.fetchUsage() }
        try require(StubProtocol.requests.isEmpty, "No request without credentials")
    }
}

func testChatGPTBothFailNoTokenLeak() async throws {
    try await withAsyncSandbox { sandbox in
        let fetcher = try chatGPTFetcher(
            sandbox, appServer: codexClient(try sandbox.script("bin/codex", "exit 1"))
        ) { _ in (500, Data(fakeToken.utf8)) }
        do {
            _ = try await fetcher.fetchUsage()
            throw Failure(description: "Both sources failed: must throw")
        } catch let error as UsageError {
            let message = "\(error) \(error.errorDescription ?? "") \(error.localizedDescription)"
            try require(!message.contains(fakeToken), "Error message leaks the token")
        }
        try require(StubProtocol.requests.count == 1, "wham must have been tried once")
    }
}

// MARK: - Freshness and errors

func stale(age: TimeInterval, five: TimeInterval = 3600, week: TimeInterval = 86400) -> Bool {
    UsageFreshness.isStale(
        fiveHour: window(1, t0.addingTimeInterval(five)),
        weekly: window(1, t0.addingTimeInterval(week)),
        fetchedAt: t0.addingTimeInterval(-age), now: t0
    )
}

func testFreshnessAge() throws {
    try require(stale(age: 1201), "Older than 20 minutes is stale")
    try require(!stale(age: 0), "Fresh")
    try require(!stale(age: 1199), "1199 s")
    try require(!stale(age: 1200), "Exactly 20 minutes is not 'more than' 20 minutes")
}

func testFreshnessReset() throws {
    try require(stale(age: 0, five: -1), "5 h window already reset")
    try require(stale(age: 0, week: -1), "Weekly window already reset")
    try require(!stale(age: 0, five: 1, week: 1), "1 s before reset is current")
}

let allErrors: [UsageError] = [
    .toolNotFound("claude"), .notSignedIn, .timedOut, .network, .httpStatus(503),
    .unrecognizedOutput, .noSubscriptionData, .processFailed(42)
]

func testErrorMessages() throws {
    let messages = allErrors.map { $0.errorDescription ?? "" }
    try require(messages.allSatisfy { !$0.isEmpty }, "Every case needs a message")
    try require(Set(messages).count == allErrors.count, "Messages must differ: \(messages)")
    for (error, message) in zip(allErrors, messages) {
        try require((error as Error).localizedDescription == message, "localizedDescription of \(error)")
        try require(message.contains("登入") == (error == .notSignedIn),
                    "Only notSignedIn may ask the user to log in: \(error) -> \(message)")
    }
    try require(messages[0].contains("claude"), "toolNotFound must name the tool")
    try require(messages[4].contains("503"), "httpStatus must show the code")
    try require(messages[7].contains("42"), "processFailed must show the exit code")
}

// MARK: - Static checks (wiring only; see spec)

func source(_ file: String) throws -> String {
    try String(contentsOf: projectDirectory.appendingPathComponent("Sources/AIStatusLight/\(file)"), encoding: .utf8)
}

func allSources() throws -> [(String, String)] {
    try fileManager.contentsOfDirectory(atPath: projectDirectory.appendingPathComponent("Sources/AIStatusLight").path)
        .filter { $0.hasSuffix(".swift") }
        .map { ($0, try source($0)) }
}

func forbid(_ needles: [String]) throws {
    let files = try allSources()
    try require(files.count > 5, "Sources not found")
    let hits = files.flatMap { name, body in needles.filter(body.contains).map { "\($0) in \(name)" } }
    try require(hits.isEmpty, "Still present: \(hits.sorted().joined(separator: ", "))")
}

func testNoMessagesProbe() throws {
    try forbid(["max_tokens", "/v1/messages", "anthropic-ratelimit", "anthropic-beta"])
}

func testNoKeychainAccess() throws {
    try forbid(["Claude Code-credentials", "SecItemCopyMatching", "kSecClass", "import Security"])
}

func testMonitorWiring() throws {
    let monitor = try source("AppMonitor.swift")
    let missing = [
        "ClaudeStatuslineBridge", "ClaudeStatuslineParser", "ClaudeUsageAccumulator",
        "ClaudeUsagePolicy.shouldRunCLI", "CodexAppServerClient"
    ].filter { !monitor.contains($0) }
    try require(missing.isEmpty, "AppMonitor is missing \(missing)")
}

func testDashboardShowsSourceAndStaleness() throws {
    let view = try source("DashboardView.swift")
    try require(view.contains("usage.source") || view.contains(".source"), "No data source shown")
    try require(view.contains("fetchedAt"), "No update time shown")
    try require(view.contains("UsageFreshness.isStale"), "No stale marker")
    try require(!view.contains("每次會花一點點額度"), "Old probe wording remains")
    try require(!view.contains("鑰匙圈"), "Old Keychain wording remains")
}

// MARK: - Acceptance additions (boundaries found while reviewing)

/// Decision 2: a window without a reset time stays "unknown", not expired.
func testFreshnessUnknownReset() throws {
    let fetched = t0.addingTimeInterval(-60)
    let unknown = window(0, fetched), known = window(5, t0.addingTimeInterval(3600))
    try require(!UsageFreshness.isStale(fiveHour: unknown, weekly: known, fetchedAt: fetched, now: t0),
                "An unknown reset time must not make fresh data stale")
    try require(UsageFreshness.isStale(fiveHour: unknown, weekly: unknown,
                                       fetchedAt: fetched, now: fetched.addingTimeInterval(1201)),
                "Unknown reset times must still expire by age")
}

/// Decision 2 must survive a later reading that only carries the other window.
func testMergeUnknownResetSurvivesPartialReading() throws {
    var accumulator = ClaudeUsageAccumulator()
    accumulator.apply(reading(five: window(0, minutes(0)), week: window(50, weekReset), at: 0, source: .claudeCLI))
    accumulator.apply(reading(five: nil, week: window(51, weekReset), at: 1))
    let usage = try unwrap(accumulator.usage, "usage")
    try require(!UsageFreshness.isStale(fiveHour: usage.fiveHour, weekly: usage.weekly,
                                        fetchedAt: usage.fetchedAt, now: minutes(2)),
                "1 minute old data is shown as expired: unknown 5 h reset became a past time")
}

/// AppMonitor re-applies the same bridge file every minute.
func testMergeReappliedFileKeepsNewerTimestamp() throws {
    let file = reading(five: window(40, fiveReset), week: window(50, weekReset), at: 0)
    var accumulator = ClaudeUsageAccumulator()
    accumulator.apply(file)
    accumulator.apply(reading(five: window(45, fiveReset), week: nil, at: 30, source: .claudeCLI))
    accumulator.apply(file)
    try expect(try unwrap(accumulator.usage, "usage"),
               window(45, fiveReset), window(50, weekReset), 30, .claudeCLI)
}

/// JSON null is common in real statusline input. Run this on macOS 13/14 too.
func testBridgeNullValues() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
        let command = try install(fixture)
        let input = Data(#"{"context_window":{"current_usage":null},"a":[null],"rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1798463687,"x":null},"seven_day":null}}"#.utf8)
        let result = try runShell(command, stdin: input, in: sandbox)
        try require(result.stdout == expectedOriginalStdout && result.status == 0, "Passthrough broke")
        let parsed = ClaudeStatuslineParser.parse(bytes(fixture.bridge.dataURL))
        try require(parsed?.fiveHour?.percentUsed == 12 && parsed?.weekly == nil,
                    "null values broke the data file: \(text(fixture.bridge.dataURL))")
    }
}

/// If the saved original is gone, the remove button must still get the user out.
func testBridgeUninstallAfterSupportFilesLost() throws {
    try withSandbox { sandbox in
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal("printf old"))
        _ = try install(fixture)
        try fileManager.removeItem(at: fixture.support)
        try fixture.bridge.install()  // the obvious repair attempt
        try fixture.bridge.uninstall()
        try require(!fixture.bridge.isInstalled(), "Still installed")
    }
}

/// A login shell that leaves a background job holding stdout must not defeat the
/// 5 s limit. ZDOTDIR keeps the real and the test HOME untouched.
func testToolLocatorBackgroundJobInProfile() throws {
    try withSandbox { sandbox in
        try "/bin/sleep 9 &\n".write(to: sandbox.url(".zprofile"), atomically: true, encoding: .utf8)
        setenv("ZDOTDIR", sandbox.directory.path, 1)
        defer { unsetenv("ZDOTDIR") }
        let start = Date()
        let found = ToolLocator.locate("aisl-no-such-tool", homeDirectory: sandbox.directory)
        let elapsed = Date().timeIntervalSince(start)
        try require(found == nil, "Nothing to find")
        try require(elapsed < 7, "locate() blocked for \(Int(elapsed)) s, as long as the background job lived")
    }
}

func testClaudeFetcherAwkwardOutput() async throws {
    try await withAsyncSandbox { sandbox in
        for body in [
            "/usr/bin/head -c 3000000 /dev/zero; echo; echo '\(sessionLine)'",
            "printf 'Current sess'; /bin/sleep 0.5; printf 'ion: 18%% used\\r\\n'",
            "echo '\(sessionLine)'; /bin/sleep 5 & exit 0"
        ] {
            let start = Date()
            let result = try await claudeFetcher(sandbox, try fakeClaude(sandbox, body)).fetchUsage()
            try require(result.fiveHour?.percentUsed == 18, "Output not parsed: \(body)")
            try require(Date().timeIntervalSince(start) < 4, "Waited for a grandchild: \(body)")
        }
        let half = try fakeClaude(sandbox, "printf 'Current sess'; exec 1>&-; exit 0")
        try await expectUsageError(.unrecognizedOutput, "closed mid-line") {
            try await claudeFetcher(sandbox, half).fetchUsage()
        }
    }
}

func testCodexAwkwardOutput() async throws {
    try await withAsyncSandbox { sandbox in
        for onRead in [
            "printf '{\"id\":%s,\"result\":%s}\\r\\n' \"$id\" '\(measuredResult)'",
            "/usr/bin/yes '{\"method\":\"n\"}' | /usr/bin/head -n 100000; \(readReply)",
            "printf '{\"id\":99,\"x\":\"'; /usr/bin/head -c 2000000 /dev/zero | /usr/bin/tr '\\0' a; printf '\"}\\n'; \(readReply)",
            "/usr/bin/head -c 3000000 /dev/zero >&2; \(readReply)"
        ] {
            try expectMeasured(try await codexClient(try fakeCodex(sandbox, onRead: onRead)).fetchUsage())
        }
        let flood = try fakeCodex(sandbox, onRead: "exec /usr/bin/yes '{\"method\":\"n\"}'")
        try await expectUsageError(.timedOut, "endless notifications") {
            try await codexClient(flood, timeout: 1).fetchUsage()
        }
        try await requireReaped(sandbox.url("codex.pid"), "Flooding server left running")
        let closes = try fakeCodex(sandbox, onRead: "printf '{\"id\":'; exec 1>&-; exec /bin/sleep 30")
        do {
            _ = try await codexClient(closes).fetchUsage()
            throw Failure(description: "Half a reply must fail")
        } catch is UsageError {}
        try await requireReaped(sandbox.url("codex.pid"), "Server that closed stdout left running")
    }
}

// MARK: - Re-verification of the 9c363e7 fixes

func isStale(_ usage: ClaudeUsage, at minute: Double) -> Bool {
    UsageFreshness.isStale(fiveHour: usage.fiveHour, weekly: usage.weekly,
                           fetchedAt: usage.fetchedAt, now: minutes(minute))
}

func testMergeUnknownResetInterleaved() throws {
    var accumulator = ClaudeUsageAccumulator()
    func apply(_ five: UsageWindow?, _ week: UsageWindow?, _ at: Double, _ source: UsageSource) throws -> ClaudeUsage {
        accumulator.apply(reading(five: five, week: week, at: at, source: source))
        return try unwrap(accumulator.usage, "usage at t+\(at)")
    }
    let first = window(0, minutes(0))
    var usage = try apply(first, window(50, weekReset), 0, .claudeCLI)
    for round in 1...6 {  // weekly only, statusline and CLI alternating
        let at = Double(round * 5)
        usage = try apply(nil, window(50 + round, weekReset), at, round % 2 == 0 ? .claudeCLI : .statusline)
        try require(usage.fiveHour.resetsAt == usage.fetchedAt && !isStale(usage, at: at + 1),
                    "Round \(round): unknown reset lost: \(usage)")
    }
    usage = try apply(first, window(50, weekReset), 0, .claudeCLI)  // old reading again
    try require(usage.fetchedAt == minutes(30) && usage.fiveHour.resetsAt == minutes(30), "Old reading moved time: \(usage)")
    try require(isStale(usage, at: 30 + 21), "No new data for 21 min must be stale")

    // unknown -> known: the real reset applies and expires normally
    usage = try apply(window(7, minutes(100)), nil, 35, .statusline)
    try require(usage.fiveHour == window(7, minutes(100)), "Known reset not taken: \(usage)")
    usage = try apply(nil, window(60, weekReset), 101, .statusline)
    try require(isStale(usage, at: 102), "A 5 h window past its real reset must be stale")

    // known -> unknown (CLI), then weekly only: unknown again, not the old time
    usage = try apply(window(0, minutes(110)), nil, 110, .claudeCLI)
    usage = try apply(nil, window(61, weekReset), 115, .statusline)
    try require(usage.fiveHour == window(0, minutes(115)) && !isStale(usage, at: 116), "\(usage)")

    // both unknown expire by age alone
    usage = try apply(window(0, minutes(200)), window(0, minutes(200)), 200, .claudeCLI)
    try require(!isStale(usage, at: 201) && isStale(usage, at: 221), "Both unknown")
}

func testToolLocatorOutputFile() throws {
    try withSandbox { sandbox in
        let tool = try sandbox.script("tools/aisl-fake-tool", "exit 0")
        let mode = sandbox.url("mode")
        let profile = sandbox.url(".zprofile")
        let temporary = fileManager.temporaryDirectory
        func leftovers() throws -> [String] {
            try fileManager.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("aisl-which-") }
        }
        func locate(_ body: String) throws -> (URL?, TimeInterval) {
            try body.write(to: profile, atomically: true, encoding: .utf8)
            let start = Date()
            let found = ToolLocator.locate("aisl-fake-tool", homeDirectory: sandbox.directory)
            return (found, Date().timeIntervalSince(start))
        }
        setenv("ZDOTDIR", sandbox.directory.path, 1)
        defer { unsetenv("ZDOTDIR") }
        let path = "export PATH=\(quoted(tool.deletingLastPathComponent().path)):$PATH\n"
        let before = try leftovers()

        let big = try locate("/usr/bin/stat -f %Lp <&1 >\(quoted(mode.path))\n/usr/bin/head -c 20000000 /dev/zero\necho\n\(path)")
        try require(big.0?.path == tool.path && big.1 < 5, "Large profile output: \(big)")
        try require(text(mode) == "600\n", "Output file mode: \(text(mode))")
        let background = try locate("/bin/sleep 9 &\n\(path)")
        try require(background.0?.path == tool.path && background.1 < 5, "Background job: \(background)")
        let hang = try locate("/bin/sleep 30\n")
        try require(hang.0 == nil && hang.1 < 7, "Hung profile: \(hang)")
        let after = try leftovers()
        try require(after == before, "Temporary files left behind: \(after)")
    }
}

func testChatGPTAppServerCauseWithoutCredentials() async throws {
    try await withAsyncSandbox { sandbox in
        let auth = #"printf '{"id":%s,"error":{"code":-1,"message":"authentication required"}}\n' "$id""#
        // Built one by one: every fake codex lives at the same path.
        let cases: [(UsageError, () throws -> CodexAppServerClient?)] = [
            (.toolNotFound("codex"), { codexClient(nil) }),
            (.processFailed(3), { codexClient(try sandbox.script("bin/dies", "exit 3")) }),
            (.timedOut, { codexClient(try fakeCodex(sandbox, onRead: "exec /bin/sleep 30"), timeout: 1) }),
            (.notSignedIn, { codexClient(try fakeCodex(sandbox, onRead: auth)) }),
            (.notSignedIn, { nil })
        ]
        for (expected, client) in cases {
            let fetcher = try chatGPTFetcher(sandbox, appServer: try client(), auth: false) { _ in (200, whamBody) }
            try await expectUsageError(expected, "no auth.json") { try await fetcher.fetchUsage() }
            try require(StubProtocol.requests.isEmpty, "No request without credentials")
        }
        let withAuth = try chatGPTFetcher(sandbox, appServer: codexClient(nil)) { _ in (503, Data()) }
        try await expectUsageError(.httpStatus(503), "fallback ran, so its cause is shown") {
            try await withAuth.fetchUsage()
        }
    }
}

func testBridgeUninstallReportsLostBackup() throws {
    for broken in [false, true] {
        try withSandbox { sandbox in
            let fixture = try makeBridge(sandbox, settings: ["statusLine": ["type": "command", "command": "printf old"], "model": "opus"])
            _ = try install(fixture)
            try require(try fixture.bridge.uninstall(), "A normal uninstall reports success")
            _ = try install(fixture)
            let backup = fixture.support.appendingPathComponent("statusline-original.json")
            if broken { try Data("{".utf8).write(to: backup) } else { try fileManager.removeItem(at: backup) }
            try require(try !fixture.bridge.uninstall(), "A lost backup must be reported")
            try require(statusLine(fixture) == nil, "Bridge still referenced")
            try require(json(bytes(fixture.settingsURL))?["model"] as? String == "opus", "Other keys lost")
        }
    }
}

func testBridgeDanglingSymlink() throws {
    for relative in [false, true] {
        try withSandbox { sandbox in
            let fixture = try makeBridge(sandbox, settings: nil)
            let target = sandbox.url("dotfiles/not yet/claude.json")
            try fileManager.createSymbolicLink(
                atPath: fixture.settingsURL.path,
                withDestinationPath: relative ? "../dotfiles/not yet/claude.json" : target.path)
            _ = try install(fixture)
            try require(isSymlink(fixture.settingsURL), "Link replaced (relative: \(relative))")
            try require(json(bytes(target))?["statusLine"] != nil, "Target not written (relative: \(relative))")
        }
    }
}

/// sh runs a trap after the foreground `cat` returns; it must then stop.
func testBridgeTermStops() throws {
    try withSandbox { sandbox in
        let original = try fakeStatusline(sandbox)
        let fixture = try makeBridge(sandbox, settings: settingsWithOriginal(original.command))
        _ = try install(fixture)
        let tmp = try sandbox.folder("term-tmp")
        let input = Pipe()
        let process = Process()
        process.executableURL = fixture.bridge.scriptURL
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": tmp.path + "/"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        usleep(500_000)
        kill(process.processIdentifier, SIGTERM)
        usleep(200_000)
        try input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        try require(!process.isRunning, "Script did not stop")
        try require(process.terminationStatus == 1, "Exit \(process.terminationStatus)")
        try require(!exists(original.count), "Original ran although the script was cancelled")
        try require(try fileManager.contentsOfDirectory(atPath: tmp.path).isEmpty, "stdin copy left behind")
    }
}

func testCLIColourCodes() throws {
    let esc = "\u{1B}"
    let reading = try parseCLI("""
    \(esc)[1mCurrent session:\(esc)[0m \(esc)[38;5;208m18% used\(esc)[0m · resets Dec 28 at 7:50pm (Asia/Taipei)
    \(esc)[32mCurrent week (all models): 21% used · day 2 of 7 · resets Jan 2, 2027 at 9pm (Asia/Taipei)\(esc)[m
    """)
    try require(reading.fiveHour == window(18, cliSessionReset) && reading.weekly == window(21, cliWeekReset), "\(reading)")
}

func testCodexExitWithoutReply() async throws {
    try await withAsyncSandbox { sandbox in
        let quiet = try sandbox.script("bin/codex", "read a; exit 0")
        try await expectUsageError(.unrecognizedOutput, "exit 0 without a reply") {
            try await codexClient(quiet).fetchUsage()
        }
    }
}

// MARK: - Runner

let tests: [(String, () async throws -> Void)] = [
    ("SL-01", testStatuslineFull), ("SL-02", testStatuslineSingleWindow),
    ("SL-03", testStatuslineMissingFields), ("SL-04", testStatuslineWrongTypes),
    ("SL-05", testStatuslineBrokenJSON),
    ("BR-01", testBridgePassthrough), ("BR-02", testBridgeExitCodes), ("BR-03", testBridgeBinaryStdin),
    ("BR-04", testBridgeStoresOnlyRateLimits), ("BR-05", testBridgeNoRateLimitsKeepsOldData),
    ("BR-06", testBridgeDataPermissions), ("BR-07", testBridgeWithoutOriginal), ("BR-08", testBridgeReinstall),
    ("BR-09", testBridgeUninstallRestores), ("BR-10", testBridgeUninstallKeepsUserReplacement),
    ("BR-11", testBridgeInvalidSettings), ("BR-12", testBridgeKeepsOtherKeys),
    ("BR-13", testBridgeSymlinkedSettings), ("BR-14", testBridgeComplexCommand),
    ("CP-01", testCLIRealOutput), ("CP-02", testCLINoiseLines), ("CP-03", testCLITimeZone),
    ("CP-04", testCLIYearRollover), ("CP-05", testCLIMissingWindow), ("CP-06", testCLIUnrecognized),
    ("CP-07", testCLINotSignedIn),
    ("MG-01", testMergeNeedsBothWindows), ("MG-02", testMergeNewerHigher), ("MG-03", testMergeOlderReadingIgnored),
    ("MG-04", testMergeStatuslineOlderWindow), ("MG-05", testMergeStatuslineSameWindowLower),
    ("MG-06", testMergeStatuslineNewerWindowLower), ("MG-07", testMergeCLIOverrides),
    ("MG-08", testMergeSingleWindow), ("MG-09", testMergePerWindow),
    ("PO-01", testPolicyNoData), ("PO-02", testPolicyStatuslineBoundary),
    ("PO-03", testPolicyAttemptBoundary), ("PO-04", testPolicyManual),
    ("CF-01", testClaudeFetcherSuccess), ("CF-02", testClaudeFetcherTimeout), ("CF-03", testClaudeFetcherNotFound),
    ("CF-04", testClaudeFetcherExitCode), ("CF-05", testClaudeFetcherNotSignedIn),
    ("CF-06", testClaudeFetcherUnrecognizedAndLargeStderr),
    ("CF-07", testClaudeFetcherSetsIgnoreVariable),
    ("CX-01", testCodexMessageOrder), ("CX-02", testCodexInterleavedNotifications),
    ("CX-03", testCodexKillsLingeringServer), ("CX-04", testCodexParseMeasured), ("CX-05", testCodexParseSwapped),
    ("CX-06", testCodexParseMissingWindow), ("CX-07", testCodexParseUnknownDuration),
    ("CX-08", testCodexErrorResponse), ("CX-09", testCodexTimeout), ("CX-10", testCodexNotFoundAndEarlyExit),
    ("GF-01", testChatGPTPrefersAppServer), ("GF-02", testChatGPTFallsBackToWham),
    ("GF-03", testChatGPTErrorsByCause), ("GF-04", testChatGPTBothFailNoTokenLeak),
    ("FR-01", testFreshnessAge), ("FR-02", testFreshnessReset), ("ER-01", testErrorMessages),
    ("ST-01", testNoMessagesProbe), ("ST-02", testNoKeychainAccess),
    ("ST-03", testMonitorWiring), ("ST-04", testDashboardShowsSourceAndStaleness),
    ("FR-03", testFreshnessUnknownReset), ("MG-10", testMergeUnknownResetSurvivesPartialReading),
    ("MG-11", testMergeReappliedFileKeepsNewerTimestamp), ("BR-15", testBridgeNullValues),
    ("BR-16", testBridgeUninstallAfterSupportFilesLost), ("TL-01", testToolLocatorBackgroundJobInProfile),
    ("CF-08", testClaudeFetcherAwkwardOutput), ("CX-11", testCodexAwkwardOutput),
    ("MG-12", testMergeUnknownResetInterleaved), ("TL-02", testToolLocatorOutputFile),
    ("GF-05", testChatGPTAppServerCauseWithoutCredentials), ("BR-17", testBridgeUninstallReportsLostBackup),
    ("BR-18", testBridgeDanglingSymlink), ("BR-19", testBridgeTermStops),
    ("CP-08", testCLIColourCodes), ("CX-12", testCodexExitWithoutReply)
]

setvbuf(stdout, nil, _IOLBF, 0)
var failed = 0
for (id, body) in tests {
    // A hung implementation must not hang verify.sh.
    let watchdog = DispatchWorkItem {
        print("  FAIL  \(id): hung for 60 s, aborting the run")
        exit(1)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
    do {
        try await body()
        print("  PASS  \(id)")
    } catch {
        failed += 1
        print("  FAIL  \(id): \(error)")
    }
    watchdog.cancel()
}
print("Official usage verification: \(tests.count) tests, \(failed) failed")
exit(failed == 0 ? 0 : 1)
