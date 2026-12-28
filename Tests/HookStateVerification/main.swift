// Spec: docs/test-specs/hooks-state.md
//
// Every test works inside its own temporary directory with fake data. Nothing
// here may read or write the real ~/.claude, ~/.codex, ~/Library, Keychain or
// UserDefaults.standard. hook.sh runs with HOME inside the sandbox and an
// environment built from scratch.
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
}

/// Table tests keep going after a bad row, so one run reports every mismatch.
struct Rows {
    private(set) var problems: [String] = []
    private var count = 0

    mutating func expect(_ ok: Bool, _ message: @autoclosure () -> String) {
        count += 1
        if !ok { problems.append(message()) }
    }

    func finish() throws {
        guard problems.isEmpty else {
            let shown = problems.prefix(4).joined(separator: "; ")
            throw Failure(description: "\(problems.count)/\(count) rows wrong: \(shown)")
        }
    }
}

let fileManager = FileManager.default
let projectDirectory = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : fileManager.currentDirectoryPath
)
let fixtures = projectDirectory.appendingPathComponent("Tests/HookStateVerification/Fixtures")

// Loosest umask, so permission checks only pass if the code sets modes itself.
umask(0)

// MARK: - File helpers

func info(_ url: URL) -> stat? {
    var result = stat()
    return lstat(url.path, &result) == 0 ? result : nil
}

func exists(_ url: URL) -> Bool { info(url) != nil }
func mode(_ url: URL) -> Int { info(url).map { Int($0.st_mode & 0o7777) } ?? -1 }
func octal(_ value: Int) -> String { String(value, radix: 8) }
func isSymlink(_ url: URL) -> Bool { info(url).map { $0.st_mode & S_IFMT == S_IFLNK } ?? false }
func mtime(_ url: URL) -> [Int] {
    info(url).map { [$0.st_mtimespec.tv_sec, $0.st_mtimespec.tv_nsec] } ?? []
}
func bytes(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
func text(_ url: URL) -> String { String(decoding: bytes(url), as: UTF8.self) }

func put(_ data: Data, at url: URL, mode: Int = 0o644, modified: Date? = nil) throws {
    try fileManager.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o755]
    )
    try data.write(to: url)
    try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    if let modified { try setModified(url, modified) }
}

func put(_ contents: String, at url: URL, mode: Int = 0o644, modified: Date? = nil) throws {
    try put(Data(contents.utf8), at: url, mode: mode, modified: modified)
}

func setModified(_ url: URL, _ date: Date) throws {
    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}

func allFiles(under directory: URL) -> [String] {
    (fileManager.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []).sorted()
}

func json(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func jsonData(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

func same(_ lhs: Any?, _ rhs: Any?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    return (lhs as AnyObject).isEqual(rhs as AnyObject)
}

// MARK: - Sandbox

final class Sandbox {
    let directory: URL
    let home: URL
    let support: URL
    /// hook.sh stdin payloads live here; excluded from leak scans.
    let inputs: URL
    let installer: HookInstaller

    init(folder: String = "sandbox") throws {
        directory = fileManager.temporaryDirectory
            .appendingPathComponent("aisl-hook-tests-\(UUID().uuidString)", isDirectory: true)
        let base = directory.appendingPathComponent(folder, isDirectory: true)
        home = base.appendingPathComponent("home", isDirectory: true)
        support = base.appendingPathComponent("Application Support/AI Status Light", isDirectory: true)
        inputs = directory.appendingPathComponent("inputs", isDirectory: true)
        for url in [home, inputs, directory.appendingPathComponent("tmp")] {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        installer = HookInstaller(homeDirectory: home, supportDirectory: support)
    }

    var events: URL { installer.eventsDirectory }

    func config(_ tool: AgentTool) -> URL {
        home.appendingPathComponent(tool == .claude ? ".claude/settings.json" : ".codex/hooks.json")
    }

    func eventFile(_ tool: AgentTool, _ session: String) -> URL {
        events.appendingPathComponent("\(tool.rawValue)-\(session).json")
    }

    func cleanUp() { try? fileManager.removeItem(at: directory) }
}

func withSandbox(folder: String = "sandbox", _ body: (Sandbox) throws -> Void) throws {
    let sandbox = try Sandbox(folder: folder)
    defer { sandbox.cleanUp() }
    try body(sandbox)
}

// MARK: - Process helpers

struct RunResult {
    let status: Int32
    let stdout: String
    let seconds: TimeInterval
}

func run(_ arguments: [String], stdin: Data, in sandbox: Sandbox,
         environment extra: [String: String] = [:]) throws -> RunResult {
    let input = sandbox.inputs.appendingPathComponent(UUID().uuidString)
    let output = sandbox.inputs.appendingPathComponent(UUID().uuidString)
    try stdin.write(to: input)
    fileManager.createFile(atPath: output.path, contents: nil)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = arguments
    process.currentDirectoryURL = sandbox.directory
    var environment = [
        "HOME": sandbox.home.path,
        "CFFIXED_USER_HOME": sandbox.home.path,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "TMPDIR": sandbox.directory.appendingPathComponent("tmp").path
    ]
    environment.merge(extra) { _, new in new }
    process.environment = environment
    process.standardInput = try FileHandle(forReadingFrom: input)
    process.standardOutput = try FileHandle(forWritingTo: output)
    process.standardError = FileHandle.nullDevice

    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    let started = Date()
    try process.run()
    if done.wait(timeout: .now() + 20) == .timedOut {
        process.terminate()
        throw Failure(description: "hook did not exit within 20 s")
    }
    return RunResult(
        status: process.terminationStatus,
        stdout: text(output),
        seconds: Date().timeIntervalSince(started)
    )
}

/// Installs and confirms the script exists, so "nothing was written" tests can
/// never pass just because there is no script.
func installScript(_ sandbox: Sandbox, _ tool: AgentTool = .claude) throws {
    try sandbox.installer.install(tool)
    try require(exists(sandbox.installer.scriptURL), "install must generate hook.sh")
}

@discardableResult
func hook(_ sandbox: Sandbox, _ tool: AgentTool, _ input: Data,
          environment: [String: String] = [:]) throws -> RunResult {
    try run([sandbox.installer.scriptURL.path, tool.rawValue], stdin: input,
            in: sandbox, environment: environment)
}

func payload(_ event: Any, session: Any = "s1", _ extra: [String: Any] = [:]) throws -> Data {
    var object = extra
    object["hook_event_name"] = event
    object["session_id"] = session
    return try jsonData(object)
}

func record(_ sandbox: Sandbox, _ tool: AgentTool, _ session: String) throws -> [String: Any] {
    let file = sandbox.eventFile(tool, session)
    guard let object = json(bytes(file)) else {
        throw Failure(description: "no readable event file \(file.lastPathComponent)")
    }
    return object
}

// MARK: - HookInstaller

let claudeEvents = [
    "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
    "Notification", "Stop", "StopFailure", "SessionEnd"
]
let codexEvents = [
    "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop",
    "Interrupt", "SessionEnd"
]
func expectedEvents(_ tool: AgentTool) -> [String] { tool == .claude ? claudeEvents : codexEvents }

func expectedCommand(_ script: URL, _ tool: AgentTool) -> String {
    let quoted = "'" + script.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return "if [ -f \(quoted) ]; then /bin/sh \(quoted) \(tool.rawValue); fi"
}

func hooksObject(_ url: URL) -> [String: Any] { json(bytes(url))?["hooks"] as? [String: Any] ?? [:] }

func groups(_ url: URL, _ event: String) -> [[String: Any]] {
    hooksObject(url)[event] as? [[String: Any]] ?? []
}

func commands(_ url: URL, _ event: String) -> [String] {
    groups(url, event)
        .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        .compactMap { $0["command"] as? String }
}

func ours(_ url: URL, _ event: String) -> [String] {
    commands(url, event).filter { $0.contains("AI Status Light/hook.sh") }
}

func fixture(_ tool: AgentTool) -> Data {
    bytes(fixtures.appendingPathComponent(
        tool == .claude ? "claude-settings-with-others.json" : "codex-hooks-with-others.json"
    ))
}

func IN01_pathsAndEventLists() throws {
    try withSandbox { sandbox in
        var rows = Rows()
        let installer = sandbox.installer
        for (name, got, want) in [
            ("scriptURL", installer.scriptURL, sandbox.support.appendingPathComponent("hook.sh")),
            ("eventsDirectory", installer.eventsDirectory,
             sandbox.support.appendingPathComponent("hook-events")),
            ("claude config", installer.configURL(for: .claude), sandbox.config(.claude)),
            ("codex config", installer.configURL(for: .codex), sandbox.config(.codex))
        ] {
            rows.expect(got.standardizedFileURL.path == want.standardizedFileURL.path,
                        "\(name) = \(got.path)")
        }
        for tool in AgentTool.allCases {
            let got = HookInstaller.events(for: tool)
            rows.expect(got.count == expectedEvents(tool).count
                            && Set(got) == Set(expectedEvents(tool)),
                        "events(\(tool.rawValue)) = \(got)")
        }
        rows.expect(AgentTool.allCases == [.claude, .codex], "allCases")
        rows.expect(AgentTool.claude.app == .claude, "claude.app")
        rows.expect(AgentTool.codex.app == .chatGPT, "codex.app must be chatGPT")
        try rows.finish()
    }
}

func IN02_freshInstallWritesContractFormat() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            try installScript(sandbox, tool)
            let file = sandbox.config(tool)
            let root = json(bytes(file)) ?? [:]
            var rows = Rows()
            rows.expect(Set(root.keys) == ["hooks"], "top-level keys \(root.keys.sorted())")
            rows.expect(Set(hooksObject(file).keys) == Set(expectedEvents(tool)),
                        "events \(hooksObject(file).keys.sorted())")
            for event in expectedEvents(tool) {
                let timeout = tool == .codex && ["Interrupt", "SessionEnd"].contains(event) ? 3 : 5
                let want: [[String: Any]] = [["hooks": [[
                    "type": "command",
                    "command": expectedCommand(sandbox.installer.scriptURL, tool),
                    "timeout": timeout
                ] as [String: Any]]]]
                rows.expect(same(groups(file, event), want),
                            "\(tool.rawValue) \(event): \(groups(file, event))")
            }
            let other: AgentTool = tool == .claude ? .codex : .claude
            rows.expect(!exists(sandbox.config(other)), "installing \(tool) touched \(other) config")
            try rows.finish()
        }
    }
}

func IN03_installKeepsOtherSettingsAndHooks() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            let file = sandbox.config(tool)
            try put(fixture(tool), at: file)
            let before = json(fixture(tool)) ?? [:]
            try sandbox.installer.install(tool)
            var after = json(bytes(file)) ?? [:]

            var rows = Rows()
            var stripped = after["hooks"] as? [String: Any] ?? [:]
            let original = before["hooks"] as? [String: Any] ?? [:]
            for event in expectedEvents(tool) {
                let current = stripped[event] as? [Any] ?? []
                let theirs = original[event] as? [Any] ?? []
                rows.expect(current.count == theirs.count + 1,
                            "\(event) has \(current.count) groups, want \(theirs.count + 1)")
                rows.expect(ours(file, event).count == 1, "\(event) must gain exactly one of ours")
                // Appended, so their groups keep their positions.
                let kept = Array(current.prefix(theirs.count))
                if original[event] == nil {
                    stripped[event] = nil
                } else {
                    stripped[event] = kept
                }
            }
            after["hooks"] = stripped
            rows.expect(same(after, before), "other settings or hooks changed")
            try rows.finish()
        }
    }
}

func IN04_repeatedInstallDoesNotDuplicate() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            let file = sandbox.config(tool)
            try put(fixture(tool), at: file)
            try sandbox.installer.install(tool)
            let once = json(bytes(file))
            try sandbox.installer.install(tool)
            try sandbox.installer.install(tool)
            for event in expectedEvents(tool) {
                try require(ours(file, event).count == 1,
                            "\(tool.rawValue) \(event): \(ours(file, event).count) copies of ours")
            }
            try require(same(json(bytes(file)), once), "Reinstall changed the settings")
        }
    }
}

func IN05_uninstallRestoresOtherContent() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            let file = sandbox.config(tool)
            try put(fixture(tool), at: file)
            try sandbox.installer.install(tool)
            try require(ours(file, "Stop").count == 1, "Install must add ours first")
            try sandbox.installer.uninstall(tool)
            try require(same(json(bytes(file)), json(fixture(tool))),
                        "Uninstall must leave exactly the original content: \(text(file))")
        }
    }
}

func IN06_uninstallRemovesEmptiedStructures() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            let file = sandbox.config(tool)
            try sandbox.installer.install(tool)
            try require(ours(file, "Stop").count == 1, "Install must add ours first")
            try sandbox.installer.uninstall(tool)
            try require(same(json(bytes(file)), [String: Any]()),
                        "Emptied groups, events and hooks must be removed: \(text(file))")

            try put(#"{"theme":"dark"}"#, at: file)
            try sandbox.installer.install(tool)
            try require(ours(file, "Stop").count == 1, "Install must add ours first")
            try sandbox.installer.uninstall(tool)
            try require(same(json(bytes(file)), ["theme": "dark"]), "Got \(text(file))")
        }
    }
}

func IN07_uninstallOnlyRemovesOwnCommands() throws {
    try withSandbox { sandbox in
        let file = sandbox.config(.claude)
        let mine = "if [ -f '/old/AI Status Light/hook.sh' ]; then /bin/sh '/old/AI Status Light/hook.sh' claude; fi"
        let start: [String: Any] = ["hooks": [
            "Stop": [["hooks": [
                ["type": "command", "command": mine],
                ["type": "command", "command": "/opt/other/hook.sh"]
            ]]],
            "UserPromptSubmit": [["hooks": [["type": "command", "command": mine]]]],
            "SessionStart": [Any]()
        ]]
        try put(try jsonData(start), at: file)
        try sandbox.installer.uninstall(.claude)
        let want: [String: Any] = ["hooks": [
            "Stop": [["hooks": [["type": "command", "command": "/opt/other/hook.sh"]]]],
            "SessionStart": [Any]()
        ]]
        try require(same(json(bytes(file)), want), "Got \(text(file))")
    }
}

func IN08_isInstalledFollowsState() throws {
    try withSandbox { sandbox in
        let installer = sandbox.installer
        try require(!installer.isInstalled(.claude) && !installer.isInstalled(.codex),
                    "Missing config means not installed")
        try put(fixture(.claude), at: sandbox.config(.claude))
        try require(!installer.isInstalled(.claude), "Other people's hooks are not ours")
        try installer.install(.claude)
        try require(installer.isInstalled(.claude), "Must report installed")
        try require(!installer.isInstalled(.codex), "Tools are independent")
        try installer.uninstall(.claude)
        try require(!installer.isInstalled(.claude), "Must report uninstalled")
        try put("{not json", at: sandbox.config(.codex))
        try require(!installer.isInstalled(.codex), "Invalid config means not installed")
    }
}

func IN09_uninstallWithoutConfigCreatesNothing() throws {
    try withSandbox { sandbox in
        // Positive control: this installer really does create the file.
        try sandbox.installer.install(.claude)
        try require(exists(sandbox.config(.claude)), "install must create settings.json")
        try sandbox.installer.uninstall(.codex)
        try require(!exists(sandbox.config(.codex)), "uninstall must not create a config")
    }
}

func IN10_invalidConfigThrowsAndIsUntouched() throws {
    let cases: [(String, String)] = [
        ("broken JSON", "{\"hooks\": "), ("empty file", ""), ("plain text", "hello"),
        ("top-level array", "[1,2]"), ("top-level string", "\"x\""),
        ("hooks array", #"{"hooks":[]}"#), ("hooks string", #"{"hooks":"x"}"#),
        ("hooks number", #"{"hooks":1}"#), ("hooks null", #"{"hooks":null}"#),
        ("event object", #"{"hooks":{"Stop":{}}}"#), ("event string", #"{"hooks":{"Stop":"x"}}"#),
        ("foreign event not array", #"{"hooks":{"PreCompact":{"a":1}}}"#)
    ]
    let old = Date(timeIntervalSince1970: 946_684_800)
    var rows = Rows()
    for tool in AgentTool.allCases {
        for (name, contents) in cases {
            for action in ["install", "uninstall"] {
                try withSandbox { sandbox in
                    let file = sandbox.config(tool)
                    try put(contents, at: file, modified: old)
                    let stamp = mtime(file)
                    var threw = false
                    do {
                        if action == "install" {
                            try sandbox.installer.install(tool)
                        } else {
                            try sandbox.installer.uninstall(tool)
                        }
                    } catch {
                        threw = true
                    }
                    let label = "\(action) \(tool.rawValue) \(name)"
                    rows.expect(threw, "\(label): did not throw")
                    rows.expect(bytes(file) == Data(contents.utf8), "\(label): bytes changed")
                    rows.expect(mtime(file) == stamp, "\(label): mtime changed")
                }
            }
        }
    }
    try rows.finish()
}

func IN11_backupHoldsThePreviousContent() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            let file = sandbox.config(tool)
            let backup = file.appendingPathExtension("aisl-backup")
            try put(fixture(tool), at: file)
            try sandbox.installer.install(tool)
            try require(bytes(backup) == fixture(tool), "Backup must equal the file before install")
            let installed = bytes(file)
            try sandbox.installer.uninstall(tool)
            try require(bytes(backup) == installed, "Backup must equal the file before uninstall")
        }
    }
}

func IN12_permissionsArePreserved() throws {
    var rows = Rows()
    for original in [0o600, 0o640, 0o644] {
        try withSandbox { sandbox in
            let file = sandbox.config(.claude)
            try put(fixture(.claude), at: file, mode: original)
            try sandbox.installer.install(.claude)
            rows.expect(ours(file, "Stop").count == 1, "not installed (\(octal(original)))")
            rows.expect(mode(file) == original, "install \(octal(original)) -> \(octal(mode(file)))")
            let backup = file.appendingPathExtension("aisl-backup")
            rows.expect(mode(backup) == original,
                        "backup of \(octal(original)) has mode \(octal(mode(backup)))")
            try sandbox.installer.uninstall(.claude)
            rows.expect(mode(file) == original, "uninstall \(octal(original)) -> \(octal(mode(file)))")
        }
    }
    try rows.finish()
}

func IN13_newConfigIs0600() throws {
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            try require(!exists(sandbox.config(tool).deletingLastPathComponent()), "Precondition")
            try sandbox.installer.install(tool)
            let file = sandbox.config(tool)
            try require(mode(file) == 0o600, "\(tool.rawValue) new config mode \(octal(mode(file)))")
        }
    }
}

func IN14_symlinkedConfigWritesToTarget() throws {
    var rows = Rows()
    for tool in AgentTool.allCases {
        for relative in [false, true] {
            try withSandbox { sandbox in
                let link = sandbox.config(tool)
                let target = sandbox.home.appendingPathComponent("dotfiles/real.json")
                try put(fixture(tool), at: target, mode: 0o640)
                try fileManager.createDirectory(
                    at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                let destination = relative ? "../dotfiles/real.json" : target.path
                try fileManager.createSymbolicLink(
                    atPath: link.path, withDestinationPath: destination)

                for action in ["install", "uninstall"] {
                    if action == "install" {
                        try sandbox.installer.install(tool)
                        rows.expect(ours(target, "Stop").count == 1, "\(action): target lacks ours")
                    } else {
                        try sandbox.installer.uninstall(tool)
                        rows.expect(same(json(bytes(target)), json(fixture(tool))),
                                    "\(action): target not restored")
                    }
                    rows.expect(isSymlink(link), "\(action): link was replaced")
                    rows.expect(
                        (try? fileManager.destinationOfSymbolicLink(atPath: link.path)) == destination,
                        "\(action): link destination changed")
                    rows.expect(mode(target) == 0o640, "\(action): target mode \(octal(mode(target)))")
                }
            }
        }
    }
    try rows.finish()
}

func IN15_pathsWithSpacesAndQuotesRunUnderShC() throws {
    try withSandbox(folder: "it's a 'quoted' dir") { sandbox in
        for tool in AgentTool.allCases {
            try installScript(sandbox, tool)
            let command = commands(sandbox.config(tool), "UserPromptSubmit").first ?? ""
            try require(!command.isEmpty, "No command for \(tool.rawValue)")
            let result = try run(["-c", command], stdin: try payload("UserPromptSubmit"), in: sandbox)
            try require(result.status == 0, "sh -c exit \(result.status): \(command)")
            try require(result.stdout.isEmpty, "Unexpected stdout \(result.stdout)")
            let saved = try record(sandbox, tool, "s1")
            try require(saved["event"] as? String == "UserPromptSubmit", "Got \(saved)")
        }
    }
}

func IN16_commandIsSilentWhenScriptIsGone() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        let command = commands(sandbox.config(.claude), "Stop").first ?? ""
        try require(!command.isEmpty, "No command installed")
        try fileManager.removeItem(at: sandbox.installer.scriptURL)
        let result = try run(["-c", command], stdin: try payload("Stop"), in: sandbox)
        try require(result.status == 0 && result.stdout.isEmpty,
                    "Missing script must be a silent no-op, got \(result.status)")
    }
}

// MARK: - hook.sh

let allowedRecordKeys: Set<String> = [
    "event", "tool_name", "notification_type", "is_interrupt", "time"
]
let recordedNotifications = [
    "permission_prompt", "idle_prompt", "elicitation_dialog", "elicitation_url_dialog",
    "agent_needs_input", "elicitation_complete", "elicitation_response"
]

func SH01_recordsOnlyTheAllowedFields() throws {
    var rows = Rows()
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            try installScript(sandbox, tool)
            for event in HookInstaller.events(for: tool) + expectedEvents(tool) {
                let extra: [String: Any] = [
                    "tool_name": "Bash", "notification_type": "idle_prompt", "is_interrupt": true,
                    "prompt": "x", "cwd": "/tmp/x"
                ]
                let before = Date().timeIntervalSince1970
                try hook(sandbox, tool, try payload(event, extra))
                let after = Date().timeIntervalSince1970
                let saved = try record(sandbox, tool, "s1")
                let time = saved["time"] as? Double ?? -1
                rows.expect(saved["event"] as? String == event, "\(event): event \(saved)")
                rows.expect(saved["tool_name"] as? String == "Bash", "\(event): tool_name")
                rows.expect(saved["notification_type"] as? String == "idle_prompt",
                            "\(event): notification_type")
                rows.expect(saved["is_interrupt"] as? Bool == true, "\(event): is_interrupt")
                rows.expect(time >= before - 2 && time <= after + 2, "\(event): time \(time)")
                rows.expect(Set(saved.keys).isSubset(of: allowedRecordKeys),
                            "\(event): keys \(saved.keys.sorted())")
            }
        }
    }
    try rows.finish()
}

func SH02_neverStoresConversationContent() throws {
    let input = bytes(fixtures.appendingPathComponent("hook-input-sentinel.json"))
    try require(json(input) != nil, "Sentinel fixture must be valid JSON")
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            try installScript(sandbox, tool)
            let result = try hook(sandbox, tool, input)
            try require(result.status == 0 && result.stdout.isEmpty, "exit \(result.status)")
            let session = "0f8b1c2e-1111-2222-3333-444455556666"
            let saved = try record(sandbox, tool, session)
            try require(saved["event"] as? String == "PreToolUse",
                        "Nested decoy keys must not win: \(saved)")
            try require(saved["tool_name"] as? String == "Bash", "tool_name \(saved)")
            try require(!(saved["is_interrupt"] as? Bool ?? false), "Nested is_interrupt won")
            try require((saved["notification_type"] as? String) == nil, "Nested type won")
            try require(Set(saved.keys).isSubset(of: allowedRecordKeys), "keys \(saved.keys)")
            let names = allFiles(under: sandbox.events)
            try require(names == ["\(tool.rawValue)-\(session).json"], "Events dir: \(names)")
            for name in allFiles(under: sandbox.directory) where !name.hasPrefix("inputs") {
                let url = sandbox.directory.appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                _ = fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
                if isDirectory.boolValue { continue }
                let contents = text(url)
                for sentinel in ["SENTINEL", "哨兵", "薪資", "decoy"] {
                    try require(!contents.contains(sentinel) && !name.contains(sentinel),
                                "\(sentinel) leaked into \(name)")
                }
            }
        }
    }
}

func SH03_largeInputIsHandledQuickly() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        let big = String(repeating: "SENTINEL \\\"quoted\\\" {}\n", count: 100_000)
        let input = try payload("PostToolUse", [
            "tool_name": "Read", "tool_input": ["content": big], "prompt": big
        ])
        try require(input.count > 4_000_000, "Precondition: input is several MB")
        let result = try hook(sandbox, .claude, input)
        try require(result.status == 0 && result.stdout.isEmpty, "exit \(result.status)")
        try require(result.seconds < 3, "Took \(result.seconds) s; hook timeout is 5 s")
        let saved = try record(sandbox, .claude, "s1")
        try require(saved["event"] as? String == "PostToolUse", "Got \(saved)")
        try require(!text(sandbox.eventFile(.claude, "s1")).contains("SENTINEL"), "Content leaked")
    }
}

func SH04_sessionIDIsValidated() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        // Positive control, including the 128 character boundary.
        for good in [String(repeating: "a", count: 128), "A-z_09", "x"] {
            try hook(sandbox, .claude, try payload("Stop", session: good))
            try require(exists(sandbox.eventFile(.claude, good)), "Valid id rejected: \(good.count)")
        }
        var rows = Rows()
        let snapshot = allFiles(under: sandbox.directory).filter { !$0.hasPrefix("inputs") }
        let bad: [Any] = [
            "../escape", "../../../escape", "..", "", String(repeating: "a", count: 129),
            "a/b", "a b", "a.b", "a\nb", "中文", "a;touch pwned", "$(touch pwned)", "a*", NSNull(), 12.5
        ]
        for value in bad {
            let result = try hook(sandbox, .claude, try payload("Stop", session: value))
            rows.expect(result.status == 0 && result.stdout.isEmpty, "\(value): exit \(result.status)")
            let now = allFiles(under: sandbox.directory).filter { !$0.hasPrefix("inputs") }
            rows.expect(now == snapshot,
                        "\(value): created \(Set(now).subtracting(snapshot).sorted())")
        }
        let result = try hook(sandbox, .claude, try jsonData(["hook_event_name": "Stop"]))
        rows.expect(result.status == 0, "missing session_id: exit \(result.status)")
        rows.expect(allFiles(under: sandbox.directory).filter { !$0.hasPrefix("inputs") } == snapshot,
                    "missing session_id: wrote a file")
        try rows.finish()
    }
}

func SH05_notificationTypesAreFiltered() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        var rows = Rows()
        for type in recordedNotifications {
            try hook(sandbox, .claude,
                     try payload("Notification", session: type, ["notification_type": type]))
            let saved = json(bytes(sandbox.eventFile(.claude, type)))
            rows.expect(saved?["notification_type"] as? String == type, "\(type) not recorded")
        }
        try hook(sandbox, .claude, try payload("PermissionRequest", session: "keep"))
        let file = sandbox.eventFile(.claude, "keep")
        let before = bytes(file)
        rows.expect(!before.isEmpty, "control event missing")
        let ignored: [Any] = [
            "auth_success", "agent_completed", "", "permission_prompt_x", "PERMISSION_PROMPT", NSNull()
        ]
        for type in ignored {
            let result = try hook(sandbox, .claude, try payload(
                "Notification", session: "keep", ["notification_type": type]))
            rows.expect(result.status == 0 && result.stdout.isEmpty, "\(type): exit \(result.status)")
            rows.expect(bytes(file) == before, "\(type): overwrote the previous state")
            try hook(sandbox, .claude, try payload(
                "Notification", session: "fresh", ["notification_type": type]))
            rows.expect(!exists(sandbox.eventFile(.claude, "fresh")), "\(type): created a file")
        }
        try rows.finish()
    }
}

func SH06_ignoreVariableSuppressesWrites() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        try hook(sandbox, .claude, try payload("Stop", session: "empty"),
                 environment: ["AI_STATUS_LIGHT_IGNORE": ""])
        try require(exists(sandbox.eventFile(.claude, "empty")), "Empty value must not suppress")
        var rows = Rows()
        for value in ["1", "0", "false", "a b"] {
            let result = try hook(sandbox, .claude, try payload("Stop", session: "ignored"),
                                  environment: ["AI_STATUS_LIGHT_IGNORE": value])
            rows.expect(result.status == 0 && result.stdout.isEmpty, "\(value): exit \(result.status)")
            rows.expect(!exists(sandbox.eventFile(.claude, "ignored")), "\(value): wrote a file")
        }
        try rows.finish()
    }
}

func SH07_nullValuesAreAccepted() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        let result = try hook(sandbox, .claude, try payload("PostToolUseFailure", [
            "tool_name": NSNull(), "notification_type": NSNull(), "is_interrupt": NSNull()
        ]))
        try require(result.status == 0 && result.stdout.isEmpty, "exit \(result.status)")
        let saved = try record(sandbox, .claude, "s1")
        try require(saved["event"] as? String == "PostToolUseFailure", "Got \(saved)")
        try require(!(saved["is_interrupt"] as? Bool ?? false), "null must not mean interrupted")
        try require(saved["tool_name"] as? String != "null", "null became the string \"null\"")
        let signals = HookEventStore(directory: sandbox.events).signals()
        try require(signals.first?.phase == .working, "Store must read it as working: \(signals)")
    }
}

func SH08_exitStatusAndStdout() throws {
    var rows = Rows()
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            try installScript(sandbox, tool)
            for event in expectedEvents(tool) + ["SomethingNew"] {
                let result = try hook(sandbox, tool, try payload(event))
                let want = tool == .codex && event == "Stop" ? "{}" : ""
                rows.expect(result.status == 0, "\(tool) \(event): exit \(result.status)")
                rows.expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == want,
                            "\(tool) \(event): stdout '\(result.stdout)'")
            }
            for garbage in ["", "not json", "[1,2]", "{\"session_id\":", "null"] {
                let result = try hook(sandbox, tool, Data(garbage.utf8))
                rows.expect(result.status == 0 && result.stdout.isEmpty,
                            "\(tool) input '\(garbage)': exit \(result.status) '\(result.stdout)'")
            }
        }
    }
    // Codex expects JSON from Stop even when nothing is recorded.
    try withSandbox { sandbox in
        try installScript(sandbox, .codex)
        for (label, result) in [
            ("ignored", try hook(sandbox, .codex, try payload("Stop"),
                                 environment: ["AI_STATUS_LIGHT_IGNORE": "1"])),
            ("bad session", try hook(sandbox, .codex, try payload("Stop", session: "../x")))
        ] {
            rows.expect(result.status == 0
                            && result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "{}",
                        "codex Stop \(label): exit \(result.status) stdout '\(result.stdout)'")
        }
    }
    try rows.finish()
}

func SH09_unwritableEventsDirectoryStillExitsZero() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        try? fileManager.removeItem(at: sandbox.events)
        try put("not a directory", at: sandbox.events)
        let result = try hook(sandbox, .claude, try payload("Stop"))
        try require(result.status == 0 && result.stdout.isEmpty,
                    "exit \(result.status) stdout '\(result.stdout)'")
        try require(text(sandbox.events) == "not a directory", "Must not destroy the blocker")
    }
}

func SH10_writesAtomically() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        try hook(sandbox, .claude, try payload("UserPromptSubmit"))
        let file = sandbox.eventFile(.claude, "s1")
        let old = bytes(file)
        try require(!old.isEmpty, "First write missing")
        let witness = sandbox.directory.appendingPathComponent("witness")
        try fileManager.linkItem(at: file, to: witness)
        try hook(sandbox, .claude, try payload("Stop"))
        try require(bytes(witness) == old, "Old inode was modified in place")
        try require(try record(sandbox, .claude, "s1")["event"] as? String == "Stop", "Not replaced")

        let input = try payload("PostToolUse")
        let group = DispatchGroup()
        let lock = NSLock()
        var statuses: [Int32] = []
        for _ in 0..<20 {
            DispatchQueue.global().async(group: group) {
                let status = (try? hook(sandbox, .claude, input))?.status ?? -1
                lock.lock(); statuses.append(status); lock.unlock()
            }
        }
        group.wait()
        try require(statuses.allSatisfy { $0 == 0 }, "Concurrent exit codes \(statuses)")
        try require(try record(sandbox, .claude, "s1")["event"] as? String == "PostToolUse",
                    "Concurrent writes must leave one complete record")
        let names = allFiles(under: sandbox.events)
        try require(names == ["claude-s1.json"], "Temporary files remain: \(names)")
    }
}

func SH11_permissions() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        try? fileManager.removeItem(at: sandbox.events)
        try hook(sandbox, .claude, try payload("Stop"))
        let file = sandbox.eventFile(.claude, "s1")
        try require(mode(file) == 0o600, "Event file mode \(octal(mode(file)))")
        try require(mode(sandbox.events) == 0o700, "Events dir mode \(octal(mode(sandbox.events)))")

        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sandbox.events.path)
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try hook(sandbox, .claude, try payload("Stop"))
        try require(mode(file) == 0o600, "Old 0644 file stayed \(octal(mode(file)))")
        try require(mode(sandbox.events) == 0o700, "Old 0755 dir stayed \(octal(mode(sandbox.events)))")
    }
}

func SH12_scriptOutputIsReadByTheStore() throws {
    try withSandbox { sandbox in
        for tool in AgentTool.allCases { try installScript(sandbox, tool) }
        let session = "0f8b1c2e-aaaa-bbbb-cccc-444455556666"
        try hook(sandbox, .claude, try payload("PreToolUse", session: session, ["tool_name": "Bash"]))
        try hook(sandbox, .codex, try payload("Stop", session: session))
        let signals = HookEventStore(directory: sandbox.events).signals()
        let claude = signals.first { $0.tool == .claude }
        let codex = signals.first { $0.tool == .codex }
        try require(signals.count == 2, "Expected two signals, got \(signals)")
        try require(claude?.session == session && claude?.phase == .working
                        && claude?.toolPending == true, "claude \(String(describing: claude))")
        try require(codex?.session == session && codex?.phase == .finished,
                    "codex \(String(describing: codex))")
    }
}

// MARK: - HookEventStore

let eventTime = 1_800_000_000.0

func writeEvent(_ sandbox: Sandbox, _ name: String, _ object: [String: Any]) throws {
    try put(try jsonData(object), at: sandbox.events.appendingPathComponent(name), mode: 0o600)
}

func ES01_eventToPhaseTable() throws {
    typealias Row = (event: String, extra: [String: Any], phase: SessionPhase, pending: Bool?)
    var table: [Row] = [
        ("UserPromptSubmit", [:], .working, false),
        ("PostToolUse", ["tool_name": "Bash"], .working, false),
        ("PostToolUse", ["tool_name": "AskUserQuestion"], .working, false),
        ("PreToolUse", ["tool_name": "Bash"], .working, true),
        ("PreToolUse", ["tool_name": "Read"], .working, true),
        ("PreToolUse", ["tool_name": NSNull()], .working, true),
        // toolPending is not specified for the question tools.
        ("PreToolUse", ["tool_name": "AskUserQuestion"], .waiting, nil),
        ("PreToolUse", ["tool_name": "ExitPlanMode"], .waiting, nil),
        ("PreToolUse", ["tool_name": "request_user_input"], .waiting, nil),
        ("PostToolUseFailure", ["is_interrupt": true], .interrupted, false),
        ("PostToolUseFailure", ["is_interrupt": false], .working, false),
        ("PostToolUseFailure", ["is_interrupt": NSNull()], .working, false),
        ("PostToolUseFailure", [:], .working, false),
        ("PermissionRequest", ["tool_name": "Bash"], .waiting, false),
        ("Stop", [:], .finished, false),
        ("StopFailure", [:], .failed, false),
        ("Interrupt", [:], .interrupted, false),
        ("SessionEnd", [:], .interrupted, false)
    ]
    for type in ["permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"] {
        table.append(("Notification", ["notification_type": type], .waiting, false))
    }
    table.append(("Notification", ["notification_type": "idle_prompt"], .interrupted, false))
    for type in ["elicitation_complete", "elicitation_response"] {
        table.append(("Notification", ["notification_type": type], .working, false))
    }

    var rows = Rows()
    for tool in AgentTool.allCases {
        for row in table {
            try withSandbox { sandbox in
                var object = row.extra
                object["event"] = row.event
                object["time"] = eventTime
                try writeEvent(sandbox, "\(tool.rawValue)-abc.json", object)
                let signals = HookEventStore(directory: sandbox.events).signals()
                let got = signals.first
                let label = "\(tool.rawValue) \(row.event) \(row.extra)"
                rows.expect(signals.count == 1 && got?.tool == tool && got?.session == "abc"
                                && got?.phase == row.phase,
                            "\(label) -> \(String(describing: got?.phase))")
                if let pending = row.pending {
                    rows.expect(got?.toolPending == pending, "\(label) toolPending")
                }
            }
        }
    }
    try rows.finish()
}

func ES02_datesAndSessionNames() throws {
    try withSandbox { sandbox in
        let uuid = "0f8b1c2e-1111-2222-3333-444455556666"
        try writeEvent(sandbox, "claude-\(uuid).json", ["event": "Stop", "time": 1_800_000_000])
        try writeEvent(sandbox, "codex-a_b-c.json", ["event": "Stop", "time": 1_800_000_000.5])
        let signals = HookEventStore(directory: sandbox.events).signals()
        let claude = signals.first { $0.tool == .claude }
        let codex = signals.first { $0.tool == .codex }
        try require(signals.count == 2, "Got \(signals)")
        try require(claude?.session == uuid, "UUID session \(String(describing: claude?.session))")
        try require(codex?.session == "a_b-c", "session \(String(describing: codex?.session))")
        for (signal, time) in [(claude, 1_800_000_000.0), (codex, 1_800_000_000.5)] {
            try require(signal?.eventDate.timeIntervalSince1970 == time, "eventDate")
            try require(signal?.lastActivity.timeIntervalSince1970 == time, "lastActivity")
        }
    }
}

func ES03_badFilesAreIgnored() throws {
    try withSandbox { sandbox in
        try require(HookEventStore(directory: sandbox.events).signals().isEmpty, "Missing directory")
        let good: [String: Any] = ["event": "Stop", "time": eventTime]
        try writeEvent(sandbox, "claude-good.json", good)
        try put("{broken", at: sandbox.events.appendingPathComponent("claude-broken.json"))
        try put("", at: sandbox.events.appendingPathComponent("claude-empty.json"))
        try put("[1]", at: sandbox.events.appendingPathComponent("claude-array.json"))
        for name in [
            "claude-tmp.json.tmp", "claude-tmp.json.12345", ".claude-hidden.json",
            "claude-tmp.tmp", "gemini-x.json", "noprefix.json"
        ] {
            try writeEvent(sandbox, name, good)
        }
        try writeEvent(sandbox, "claude-unknown.json", ["event": "BrandNew", "time": eventTime])
        try writeEvent(sandbox, "claude-notype.json", ["event": "Notification", "time": eventTime])
        try writeEvent(sandbox, "claude-othertype.json", [
            "event": "Notification", "notification_type": "auth_success", "time": eventTime
        ])
        try writeEvent(sandbox, "claude-notime.json", ["event": "Stop"])
        let sessions = HookEventStore(directory: sandbox.events).signals().map(\.session)
        try require(sessions == ["good"], "Only the good file may be read, got \(sessions.sorted())")
    }
}

func ES04_pruneRemovesOnlyOldEvents() throws {
    try withSandbox { sandbox in
        let cutoff = Date(timeIntervalSince1970: eventTime)
        for (name, time) in [("claude-old.json", eventTime - 3600), ("codex-new.json", eventTime + 3600)] {
            try writeEvent(sandbox, name, ["event": "Stop", "time": time])
            try setModified(sandbox.events.appendingPathComponent(name),
                            Date(timeIntervalSince1970: time))
        }
        let store = HookEventStore(directory: sandbox.events)
        store.prune(olderThan: cutoff)
        try require(allFiles(under: sandbox.events) == ["codex-new.json"],
                    "After prune: \(allFiles(under: sandbox.events))")
        try require(store.signals().map(\.session) == ["new"], "New event must survive")
        HookEventStore(directory: sandbox.home.appendingPathComponent("none")).prune(olderThan: cutoff)
    }
}

// MARK: - CodexRolloutReader

func rolloutDate(_ value: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: value)!
}

func metaLine(_ payload: String = #""id":"the-id","session_id":"the-session""#) -> String {
    #"{"timestamp":"2026-12-28T01:00:00.000Z","type":"session_meta","payload":{\#(payload)}}"# + "\n"
}

func lifecycle(_ type: String, _ timestamp: String = "2026-12-28T01:02:03.456Z") -> String {
    #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"\#(type)","turn_id":"t"}}"# + "\n"
}

let rolloutNow = Date(timeIntervalSince1970: 1_800_000_000)

func sessions(_ sandbox: Sandbox) -> URL {
    sandbox.home.appendingPathComponent(".codex/sessions", isDirectory: true)
}

func rolloutURL(_ sandbox: Sandbox, _ name: String, day: String = "2026/12/28") -> URL {
    sessions(sandbox).appendingPathComponent("\(day)/rollout-2026-12-28T01-00-00-\(name).jsonl")
}

func append(_ string: String, to url: URL, modified: Date) throws {
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(string.utf8))
    try handle.close()
    try setModified(url, modified)
}

func reader(_ sandbox: Sandbox, interval: TimeInterval = 10) -> CodexRolloutReader {
    CodexRolloutReader(sessionsDirectory: sessions(sandbox), rescanInterval: interval)
}

func RR01_lifecycleEventsMapToPhases() throws {
    var rows = Rows()
    for (type, phase) in [
        ("task_started", SessionPhase.working), ("task_complete", .finished), ("turn_aborted", .interrupted)
    ] {
        try withSandbox { sandbox in
            let modified = rolloutNow.addingTimeInterval(-7)
            try put(metaLine() + lifecycle(type), at: rolloutURL(sandbox, "a"), modified: modified)
            let signals = reader(sandbox).signals(now: rolloutNow)
            let got = signals.first
            rows.expect(signals.count == 1 && got?.phase == phase, "\(type) -> \(signals)")
            rows.expect(got?.tool == .codex && got?.session == "the-session", "\(type) identity")
            let want = rolloutDate("2026-12-28T01:02:03.456Z")
            rows.expect(abs((got?.eventDate ?? .distantPast).timeIntervalSince(want)) < 0.002,
                        "\(type) eventDate is the line timestamp")
            rows.expect(abs((got?.lastActivity ?? .distantPast).timeIntervalSince(modified)) < 0.002,
                        "\(type) lastActivity is the mtime")
        }
    }
    try rows.finish()
}

func RR02_lastLifecycleEventWins() throws {
    try withSandbox { sandbox in
        try put(metaLine()
                    + lifecycle("task_started", "2026-12-28T01:00:01.000Z")
                    + lifecycle("task_complete", "2026-12-28T01:00:02.000Z")
                    + lifecycle("task_started", "2026-12-28T01:00:03.000Z")
                    + lifecycle("token_count", "2026-12-28T01:00:04.000Z"),
                at: rolloutURL(sandbox, "a"), modified: rolloutNow)
        let got = reader(sandbox).signals(now: rolloutNow).first
        try require(got?.phase == .working, "Got \(String(describing: got))")
        try require(got?.eventDate == rolloutDate("2026-12-28T01:00:03.000Z"), "eventDate")
    }
}

func RR03_sessionFallsBackToID() throws {
    try withSandbox { sandbox in
        try put(metaLine(#""id":"only-id""#) + lifecycle("task_started"),
                at: rolloutURL(sandbox, "a"), modified: rolloutNow)
        let got = reader(sandbox).signals(now: rolloutNow)
        try require(got.map(\.session) == ["only-id"], "Got \(got)")
    }
}

func RR04_searchesRecursivelyForRolloutFilesOnly() throws {
    try withSandbox { sandbox in
        try require(reader(sandbox).signals(now: rolloutNow).isEmpty, "Missing directory")
        for (name, day) in [("a", "2026/12/28"), ("b", "2026/11/30"), ("c", "2025/01/02")] {
            try put(metaLine(#""id":"\#(name)""#) + lifecycle("task_started"),
                    at: rolloutURL(sandbox, name, day: day), modified: rolloutNow)
        }
        for name in ["other.jsonl", "rollout-x.json", "rollout-x.jsonl.bak"] {
            try put(metaLine(#""id":"wrong""#) + lifecycle("task_started"),
                    at: sessions(sandbox).appendingPathComponent("2026/12/28/\(name)"),
                    modified: rolloutNow)
        }
        let got = reader(sandbox).signals(now: rolloutNow).map(\.session).sorted()
        try require(got == ["a", "b", "c"], "Got \(got)")
    }
}

func RR05_textMentioningEventsIsNotMisread() throws {
    try withSandbox { sandbox in
        try put(bytes(fixtures.appendingPathComponent("rollout-decoys.jsonl")),
                at: rolloutURL(sandbox, "a"), modified: rolloutNow)
        let got = reader(sandbox).signals(now: rolloutNow)
        try require(got.count == 1 && got.first?.phase == .finished, "Decoys won: \(got)")
        try require(got.first?.eventDate == rolloutDate("2026-12-28T01:02:03.456Z"), "eventDate")
    }
}

func RR06_findsEventFarFromTheEndOfALargeFile() throws {
    let filler = #"{"timestamp":"2026-12-28T01:03:00.000Z","type":"response_item","payload":{"type":"message","content":"\#(String(repeating: "x", count: 4000)) task_complete"}}"# + "\n"
    let huge = #"{"timestamp":"2026-12-28T01:03:01.000Z","type":"response_item","payload":{"type":"reasoning","content":"\#(String(repeating: "y", count: 3_000_000))"}}"# + "\n"
    try withSandbox { sandbox in
        let longMeta = metaLine(#""id":"the-id","instructions":"\#(String(repeating: "i", count: 200_000))","session_id":"the-session""#)
        let contents = longMeta + lifecycle("task_started")
            + String(repeating: filler, count: 1200) + huge
        try require(contents.utf8.count > 7_000_000, "Precondition: several MB")
        try put(contents, at: rolloutURL(sandbox, "a"), modified: rolloutNow)
        let got = reader(sandbox).signals(now: rolloutNow)
        try require(got.first?.session == "the-session" && got.first?.phase == .working, "Got \(got)")
    }
}

func RR07_appendedContentUpdatesTheState() throws {
    try withSandbox { sandbox in
        let file = rolloutURL(sandbox, "a")
        try put(metaLine() + lifecycle("task_started"), at: file,
                modified: rolloutNow.addingTimeInterval(-20))
        let subject = reader(sandbox, interval: 3600)
        try require(subject.signals(now: rolloutNow).first?.phase == .working, "Initial state")
        try append(lifecycle("task_complete", "2026-12-28T01:05:00.000Z"), to: file, modified: rolloutNow)
        var got = subject.signals(now: rolloutNow.addingTimeInterval(1)).first
        try require(got?.phase == .finished && got?.lastActivity == rolloutNow,
                    "After append: \(String(describing: got))")
        // More output without a lifecycle event keeps the phase but moves lastActivity.
        let later = rolloutNow.addingTimeInterval(2)
        try append(lifecycle("token_count"), to: file, modified: later)
        got = subject.signals(now: rolloutNow.addingTimeInterval(3)).first
        try require(got?.phase == .finished && got?.lastActivity == later,
                    "After unrelated append: \(String(describing: got))")
    }
}

func RR08_halfLinesAreIgnored() throws {
    try withSandbox { sandbox in
        let file = rolloutURL(sandbox, "a")
        let complete = lifecycle("task_complete", "2026-12-28T01:05:00.000Z")
        let half = String(complete.prefix(complete.count / 2))
        let rest = String(complete.dropFirst(complete.count / 2))
        try put(metaLine() + lifecycle("task_started") + half, at: file, modified: rolloutNow)
        let subject = reader(sandbox)
        try require(subject.signals(now: rolloutNow).first?.phase == .working, "Half line must be ignored")
        try append(rest, to: file, modified: rolloutNow.addingTimeInterval(1))
        let got = subject.signals(now: rolloutNow.addingTimeInterval(2))
        try require(got.first?.phase == .finished, "Completed line must be read: \(got)")
    }
}

func RR09_noNewScanWithinTheInterval() throws {
    try withSandbox { sandbox in
        try put(metaLine(#""id":"first""#) + lifecycle("task_started"),
                at: rolloutURL(sandbox, "a"), modified: rolloutNow)
        let subject = reader(sandbox, interval: 100)
        try require(subject.signals(now: rolloutNow).map(\.session) == ["first"], "Initial scan")
        try put(metaLine(#""id":"second""#) + lifecycle("task_started"),
                at: rolloutURL(sandbox, "b"), modified: rolloutNow)
        let early = subject.signals(now: rolloutNow.addingTimeInterval(99)).map(\.session)
        try require(early == ["first"], "Rescanned too early: \(early)")
        let late = subject.signals(now: rolloutNow.addingTimeInterval(101)).map(\.session).sorted()
        try require(late == ["first", "second"], "Did not rescan: \(late)")
    }
}

func RR10_onlyFilesWithin24Hours() throws {
    var rows = Rows()
    for (age, visible) in [(86_399.0, true), (86_400.0, true), (86_401.0, false)] {
        try withSandbox { sandbox in
            try put(metaLine() + lifecycle("task_started"), at: rolloutURL(sandbox, "a"),
                    modified: rolloutNow.addingTimeInterval(-age))
            let count = reader(sandbox).signals(now: rolloutNow).count
            rows.expect(count == (visible ? 1 : 0), "age \(age): \(count) signals")
        }
    }
    try rows.finish()
}

func RR11_filesWithoutLifecycleEventsReturnNothing() throws {
    try withSandbox { sandbox in
        try put(metaLine(#""id":"quiet""#) + lifecycle("token_count"),
                at: rolloutURL(sandbox, "a"), modified: rolloutNow)
        try put("", at: rolloutURL(sandbox, "b"), modified: rolloutNow)
        try put(metaLine(#""id":"meta-only""#), at: rolloutURL(sandbox, "c"), modified: rolloutNow)
        try put(metaLine(#""id":"live""#) + lifecycle("task_started"),
                at: rolloutURL(sandbox, "d"), modified: rolloutNow)
        let got = reader(sandbox).signals(now: rolloutNow).map(\.session)
        try require(got == ["live"], "Got \(got)")
    }
}

// MARK: - SessionStateResolver

let now = Date(timeIntervalSince1970: 1_800_000_000)

/// age = seconds since lastActivity; eventAge defaults to the same.
func signal(_ phase: SessionPhase, age: TimeInterval, eventAge: TimeInterval? = nil,
            tool: AgentTool = .codex, session: String = "s", pending: Bool = false) -> SessionSignal {
    SessionSignal(
        tool: tool, session: session, phase: phase,
        eventDate: now.addingTimeInterval(-(eventAge ?? age)),
        lastActivity: now.addingTimeInterval(-age), toolPending: pending
    )
}

func opinion(hooks: [SessionSignal] = [], rollout: [SessionSignal] = [],
             app: AIApp = .chatGPT) -> SourceOpinion {
    SessionStateResolver.opinions(hooks: hooks, rollout: rollout, now: now)[app] ?? SourceOpinion.none
}

let generating = SourceOpinion.active(.generating)
let attention = SourceOpinion.active(.needsAttention)
let failedState = SourceOpinion.active(.error)
let done = SourceOpinion.ended(completed: true)
let stopped = SourceOpinion.ended(completed: false)
let silent = SourceOpinion.none

func checkTimeout(_ rows: inout Rows, _ label: String, limit: TimeInterval, active: SourceOpinion,
                  _ make: (TimeInterval) -> SourceOpinion) {
    for (age, want) in [
        (0, active), (limit - 1, active), (limit, active), (limit + 1, stopped),
        (limit + 29, stopped), (limit + 30, stopped), (limit + 31, silent)
    ] {
        let got = make(age)
        rows.expect(got == want, "\(label) age \(Int(age)): \(got), want \(want)")
    }
}

func RS01_timeoutBoundaries() throws {
    var rows = Rows()
    checkTimeout(&rows, "hook working", limit: 600, active: generating) {
        opinion(hooks: [signal(.working, age: $0)])
    }
    checkTimeout(&rows, "hook toolPending", limit: 3600, active: generating) {
        opinion(hooks: [signal(.working, age: $0, pending: true)])
    }
    checkTimeout(&rows, "rollout working", limit: 900, active: generating) {
        opinion(rollout: [signal(.working, age: $0)])
    }
    checkTimeout(&rows, "hook waiting", limit: 3600, active: attention) {
        opinion(hooks: [signal(.waiting, age: $0)])
    }
    checkTimeout(&rows, "hook failed", limit: 60, active: failedState) {
        opinion(hooks: [signal(.failed, age: $0)])
    }
    try rows.finish()
}

func RS02_terminalEventsLastThirtySeconds() throws {
    var rows = Rows()
    for (phase, ended) in [(SessionPhase.finished, done), (.interrupted, stopped)] {
        for (age, want) in [(0.0, ended), (29, ended), (30, ended), (31, silent), (3600, silent)] {
            let fromHook = opinion(hooks: [signal(phase, age: age)])
            let fromRollout = opinion(rollout: [signal(phase, age: age)])
            rows.expect(fromHook == want, "hook \(phase) age \(age): \(fromHook)")
            rows.expect(fromRollout == want, "rollout \(phase) age \(age): \(fromRollout)")
        }
    }
    try rows.finish()
}

func RS03_ageIsMeasuredFromLastActivity() throws {
    var rows = Rows()
    let long = opinion(rollout: [signal(.working, age: 5, eventAge: 5000)])
    rows.expect(long == generating, "long rollout turn: \(long)")
    let ended = opinion(rollout: [signal(.finished, age: 5, eventAge: 5000)])
    rows.expect(ended == done, "finished, recent activity: \(ended)")
    let stale = opinion(hooks: [signal(.working, age: 700, eventAge: 1)])
    rows.expect(stale == silent, "stale activity despite recent eventDate: \(stale)")
    try rows.finish()
}

func RS04_hooksBeatRolloutUnlessRolloutIsMoreThanFiveSecondsNewer() throws {
    var rows = Rows()
    // delta = rollout.eventDate - hook.eventDate
    for (delta, useRollout) in [(-60.0, false), (0, false), (4, false), (5, false), (6, true), (60, true)] {
        let a = opinion(hooks: [signal(.waiting, age: 100)],
                        rollout: [signal(.working, age: 100 - delta)])
        rows.expect(a == (useRollout ? generating : attention), "waiting/working delta \(delta): \(a)")
        let b = opinion(hooks: [signal(.working, age: 100)],
                        rollout: [signal(.finished, age: 1, eventAge: 100 - delta)])
        rows.expect(b == (useRollout ? done : generating), "working/finished delta \(delta): \(b)")
        let c = opinion(hooks: [signal(.finished, age: 100)],
                        rollout: [signal(.working, age: 100 - delta)])
        rows.expect(c == (useRollout ? generating : silent), "finished/working delta \(delta): \(c)")
    }
    try rows.finish()
}

func RS05_expiredHookFallsBackToRollout() throws {
    var rows = Rows()
    // Rollout is older by eventDate than the hook, but its file is still being written.
    for (label, phase, pending, age, expired) in [
        ("working", SessionPhase.working, false, 599.0, false),
        ("working", .working, false, 601, true),
        ("toolPending", .working, true, 3599, false),
        ("toolPending", .working, true, 3601, true),
        ("waiting", .waiting, false, 3599, false),
        ("waiting", .waiting, false, 3601, true)
    ] {
        // The rollout state differs from the hook state, so the winner is visible.
        let rolloutPhase: SessionPhase = phase == .waiting ? .working : .waiting
        let hookView = phase == .waiting ? attention : generating
        let rolloutView = phase == .waiting ? generating : attention
        let got = opinion(hooks: [signal(phase, age: age, pending: pending)],
                          rollout: [signal(rolloutPhase, age: 2, eventAge: age + 10)])
        let want = expired ? rolloutView : hookView
        rows.expect(got == want, "\(label) age \(Int(age)): \(got), want \(want)")
    }
    try rows.finish()
}

func RS06_hookTerminalOverridesStaleTaskStarted() throws {
    var rows = Rows()
    for (phase, ended) in [(SessionPhase.finished, done), (.interrupted, stopped)] {
        for (age, want) in [(10.0, ended), (31, silent), (600, silent)] {
            let got = opinion(hooks: [signal(phase, age: age)],
                              rollout: [signal(.working, age: 1, eventAge: age + 60)])
            rows.expect(got == want, "\(phase) age \(age): \(got), want \(want)")
        }
    }
    try rows.finish()
}

func RS07_sessionsAreKeyedByToolAndSession() throws {
    var rows = Rows()
    let two = opinion(hooks: [signal(.finished, age: 1, session: "a")],
                      rollout: [signal(.working, age: 1, session: "b")])
    rows.expect(two == generating, "other session's rollout: \(two)")
    let map = SessionStateResolver.opinions(
        hooks: [signal(.waiting, age: 1, tool: .claude, session: "x")],
        rollout: [signal(.working, age: 1, tool: .codex, session: "x")], now: now)
    rows.expect(map[.claude] == attention, "claude x: \(String(describing: map[.claude]))")
    rows.expect(map[.chatGPT] == generating, "codex x: \(String(describing: map[.chatGPT]))")
    let only = SessionStateResolver.opinions(
        hooks: [signal(.working, age: 1, tool: .claude)], rollout: [], now: now)
    rows.expect(only[.claude] == generating, "claude only")
    rows.expect((only[.chatGPT] ?? SourceOpinion.none) == silent, "no data for chatGPT")
    try rows.finish()
}

func RS08_activeSessionsUseHighestPriority() throws {
    let working = signal(.working, age: 3, session: "w")
    let waiting = signal(.waiting, age: 2, session: "a")
    let failed = signal(.failed, age: 4, session: "f")
    let finished = signal(.finished, age: 1, session: "d")
    var rows = Rows()
    for (label, list, want) in [
        ("working", [working], generating),
        ("working+waiting", [working, waiting], attention),
        ("working+failed", [working, failed], failedState),
        ("waiting+failed", [waiting, failed], failedState),
        ("all", [working, waiting, failed, finished], failedState),
        ("working+newer finished", [working, finished], generating)
    ] {
        for order in [list, list.reversed()] {
            let got = opinion(hooks: Array(order))
            rows.expect(got == want, "\(label): \(got), want \(want)")
        }
    }
    try rows.finish()
}

func RS09_latestEndDecidesCompletion() throws {
    var rows = Rows()
    for (label, finishedAge, interruptedAge, want) in [
        ("finished newer", 2.0, 20.0, done), ("interrupted newer", 20, 2, stopped),
        ("only finished still in window", 2, 40, done), ("only interrupted in window", 40, 2, stopped),
        ("both expired", 40, 50, silent)
    ] {
        let list = [
            signal(.finished, age: finishedAge, session: "f"),
            signal(.interrupted, age: interruptedAge, session: "i")
        ]
        for order in [list, list.reversed()] {
            let got = opinion(hooks: Array(order))
            rows.expect(got == want, "\(label): \(got), want \(want)")
        }
    }
    try rows.finish()
}

func checkCombine(_ rows: inout Rows, _ input: SourceOpinion, _ ax: ActivityState,
                  _ state: ActivityState, _ suppress: Bool) {
    let got = SessionStateResolver.combine(input, accessibility: ax)
    rows.expect(got.state == state && got.suppressCompletion == suppress,
                "\(input) + \(ax): (\(got.state), \(got.suppressCompletion)), want (\(state), \(suppress))")
}

func CB01_activeBeatsAccessibility() throws {
    var rows = Rows()
    for state in ActivityState.allCases {
        for ax in ActivityState.allCases {
            checkCombine(&rows, .active(state), ax, state, false)
        }
    }
    try rows.finish()
}

func CB02_endedKeepsOnlyBusyAccessibility() throws {
    var rows = Rows()
    for completed in [true, false] {
        for ax in ActivityState.allCases {
            let busy = [ActivityState.generating, .needsAttention, .error].contains(ax)
            checkCombine(&rows, .ended(completed: completed), ax, busy ? ax : .idle, !completed)
        }
    }
    try rows.finish()
}

func CB03_noOpinionFollowsAccessibility() throws {
    var rows = Rows()
    for ax in ActivityState.allCases {
        checkCombine(&rows, silent, ax, ax, false)
    }
    try rows.finish()
}

// MARK: - Wiring checks
// AppMonitor and the views cannot be instantiated safely, so these read source.

func source(_ relativePath: String) throws -> String {
    try String(contentsOf: projectDirectory.appendingPathComponent(relativePath), encoding: .utf8)
        .components(separatedBy: "\n")
        .map { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : line
        }
        .joined(separator: "\n")
}

func appSources() throws -> [String: String] {
    var result: [String: String] = [:]
    for name in allFiles(under: projectDirectory.appendingPathComponent("Sources/AIStatusLight"))
    where name.hasSuffix(".swift") {
        result[name] = try source("Sources/AIStatusLight/\(name)")
    }
    return result
}

func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
    let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
}

/// The `{ ... }` block that starts at the first brace after `offset`.
func block(_ text: NSString, after offset: Int) -> NSRange? {
    var depth = 0
    var start = -1
    for index in offset..<text.length {
        let character = text.character(at: index)
        if character == 123 {
            if depth == 0 { start = index }
            depth += 1
        } else if character == 125, depth > 0 {
            depth -= 1
            if depth == 0 { return NSRange(location: start, length: index - start + 1) }
        }
    }
    return nil
}

func WR01_appMonitorUsesTheNewSources() throws {
    let monitor = try source("Sources/AIStatusLight/AppMonitor.swift")
    var rows = Rows()
    for gone in ["ChatGPTLocalState", "ClaudeLocalState"] {
        rows.expect(monitor.range(of: gone, options: .caseInsensitive) == nil,
                    "AppMonitor still references \(gone)")
    }
    for required in [
        "HookEventStore", "CodexRolloutReader", "SessionStateResolver.opinions", ".combine(",
        "suppressCompletion"
    ] {
        rows.expect(monitor.contains(required), "AppMonitor is missing \(required)")
    }
    try rows.finish()
}

func WR02_installOnlyFromTheInstallButton() throws {
    var files = try appSources()
    files["HookInstaller.swift"] = nil
    let panelFiles = Set(files.filter { !matches(#"struct\s+HooksPanel\b"#, $0.value).isEmpty }.keys)
    try require(!panelFiles.isEmpty, "No struct HooksPanel")

    struct Function { let file: String; let name: String; let body: NSRange }
    var functions: [Function] = []
    for (file, text) in files {
        let ns = text as NSString
        for match in matches(#"\bfunc\s+(\w+)"#, text) {
            if let body = block(ns, after: NSMaxRange(match.range)) {
                functions.append(Function(file: file, name: ns.substring(with: match.range(at: 1)), body: body))
            }
        }
    }
    // Functions that reach install, directly or through another function.
    var installing = Set<String>()
    func reachesInstall(_ text: String) -> Bool {
        !matches(#"\.install\("#, text).isEmpty || installing.contains { name in
            !matches(#"(?<!func )\b\#(name)\s*\("#, text).isEmpty
        }
    }
    var grew = true
    while grew {
        grew = false
        for function in functions where !installing.contains(function.name) {
            if reachesInstall((files[function.file]! as NSString).substring(with: function.body)) {
                installing.insert(function.name)
                grew = true
            }
        }
    }

    var rows = Rows()
    var directCalls = 0
    for (file, text) in files {
        for match in matches(#"\.install\("#, text) {
            directCalls += 1
            let insideFunction = functions.contains {
                $0.file == file && NSLocationInRange(match.range.location, $0.body)
            }
            rows.expect(panelFiles.contains(file) || insideFunction, "\(file): install outside a function")
        }
        // Code that runs without a click must not reach install.
        let ns = text as NSString
        for pattern in [
            #"^\s*(?:\w+\s+)*init\s*\("#, #"\.onAppear\b"#, #"\.task\b(?=\s*[({])"#,
            #"\bfunc\s+(?:refresh|timerFired)\b"#
        ] {
            for match in matches(pattern, text) {
                guard let body = block(ns, after: NSMaxRange(match.range)) else { continue }
                rows.expect(!reachesInstall(ns.substring(with: body)),
                            "\(file): install reachable from \(ns.substring(with: match.range))")
            }
        }
        for name in installing where !panelFiles.contains(file) {
            for match in matches(#"(?<!func )\b\#(name)\s*\("#, text) {
                let wrapped = functions.contains {
                    $0.file == file && installing.contains($0.name)
                        && NSLocationInRange(match.range.location, $0.body)
                }
                rows.expect(wrapped, "\(file): \(name)() called outside the panel")
            }
        }
    }
    rows.expect(directCalls > 0, "Nothing calls HookInstaller.install")
    let panel = panelFiles.map { files[$0]! }.joined(separator: "\n")
    rows.expect(panel.contains("Button"), "HooksPanel has no Button")
    rows.expect(!matches(#"\.install\("#, panel).isEmpty
                    || installing.contains { !matches(#"\b\#($0)\b"#, panel).isEmpty },
                "HooksPanel cannot reach install")
    try rows.finish()
}

func WR03_dashboardShowsTheHooksPanel() throws {
    try require(try source("Sources/AIStatusLight/DashboardView.swift").contains("HooksPanel()"),
                "DashboardView does not place HooksPanel()")
    try require(try appSources().values.contains { !matches(#"struct\s+HooksPanel\b"#, $0).isEmpty },
                "No struct HooksPanel")
}

// MARK: - Acceptance additions

/// A dotfiles link whose target is temporarily missing must not become a plain file.
func IN17_danglingSymlinkIsNotReplaced() throws {
    var rows = Rows()
    for tool in AgentTool.allCases {
        try withSandbox { sandbox in
            let link = sandbox.config(tool)
            try fileManager.createDirectory(
                at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            let destination = sandbox.home.appendingPathComponent("unmounted/real.json").path
            try fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
            // Writing to the target or refusing are both fine.
            try? sandbox.installer.install(tool)
            rows.expect(isSymlink(link), "\(tool.rawValue): dangling link was replaced by a file")
        }
    }
    try rows.finish()
}

/// Valid JSON that plutil rejects: a NUL escape (binary command output) and a
/// lone surrogate (text truncated inside an emoji).
func SH13_unusualEscapesStillRecord() throws {
    var rows = Rows()
    for (name, escape) in [("NUL", #"\u0000"#), ("lone surrogate", #"\ud83d"#)] {
        for (tool, event) in [(AgentTool.claude, "PostToolUse"), (.codex, "Stop")] {
            try withSandbox { sandbox in
                try installScript(sandbox, tool)
                let input = #"{"hook_event_name":"\#(event)","session_id":"s1","tool_response":"a\#(escape)b"}"#
                let result = try hook(sandbox, tool, Data(input.utf8))
                rows.expect(result.status == 0, "\(name) \(tool.rawValue): exit \(result.status)")
                rows.expect(json(bytes(sandbox.eventFile(tool, "s1")))?["event"] as? String == event,
                            "\(name) \(tool.rawValue) \(event): not recorded")
                if tool == .codex {
                    rows.expect(result.stdout == "{}\n", "\(name): Codex Stop printed \(result.stdout.debugDescription)")
                }
            }
        }
    }
    try rows.finish()
}

func SH14_hostileValuesAndLinksStayContained() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        var rows = Rows()
        for name in ["$(touch PWN)", "`touch PWN`", "a;touch PWN", #"a","event":"Stop"#, "a\\", "a\nb"] {
            try hook(sandbox, .claude, try payload("PreToolUse", ["tool_name": name]))
            let got = try record(sandbox, .claude, "s1")
            rows.expect(Set(got.keys) == ["event", "time"] && got["event"] as? String == "PreToolUse",
                        "\(name.debugDescription) -> \(got)")
        }
        rows.expect(!allFiles(under: sandbox.directory).contains { $0.hasSuffix("PWN") },
                    "a value was executed")

        let outside = sandbox.directory.appendingPathComponent("outside", isDirectory: true)
        let victim = outside.appendingPathComponent("victim")
        try put("keep", at: victim)
        let file = sandbox.eventFile(.claude, "s1")
        try fileManager.removeItem(at: file)
        try fileManager.createSymbolicLink(at: file, withDestinationURL: victim)
        try hook(sandbox, .claude, try payload("Stop"))
        rows.expect(text(victim) == "keep", "wrote through a symlinked event file")

        try fileManager.removeItem(at: sandbox.events)
        try fileManager.createSymbolicLink(at: sandbox.events, withDestinationURL: outside)
        try hook(sandbox, .claude, try payload("Stop"))
        rows.expect(allFiles(under: outside) == ["victim"],
                    "wrote into a symlinked events dir: \(allFiles(under: outside))")
        try rows.finish()
    }
}

func SH15_concurrentMixedEventsNeverCorrupt() throws {
    try withSandbox { sandbox in
        try installScript(sandbox)
        let events = ["PreToolUse", "PostToolUse", "PermissionRequest", "Stop"]
        let inputs = try (0..<80).map {
            try payload(events[$0 % 4], ["pad": String(repeating: "x", count: $0 * 97 % 5000)])
        }
        try hook(sandbox, .claude, inputs[0])
        let file = sandbox.eventFile(.claude, "s1")
        let group = DispatchGroup()
        let lock = NSLock()
        var statuses: [Int32] = []
        for input in inputs {
            DispatchQueue.global().async(group: group) {
                let status = (try? hook(sandbox, .claude, input))?.status ?? -1
                lock.lock(); statuses.append(status); lock.unlock()
            }
        }
        var corrupt = 0
        while group.wait(timeout: .now()) == .timedOut {
            if json(bytes(file))?["event"] == nil { corrupt += 1 }
        }
        try require(statuses.count == 80 && statuses.allSatisfy { $0 == 0 }, "exit codes \(statuses)")
        try require(corrupt == 0, "\(corrupt) reads saw a partial record")
        try require(allFiles(under: sandbox.events) == ["claude-s1.json"], "temporary files remain")
    }
}

/// Generous limits: these catch re-reading the whole file, not a slow machine.
func RR12_multiMegabyteFilesStayFast() throws {
    try withSandbox { sandbox in
        let sessions = sandbox.directory.appendingPathComponent("sessions")
        let file = sessions.appendingPathComponent("rollout-big.jsonl")
        let line = #"{"type":"response_item","payload":{"text":""# + String(repeating: "a", count: 1000) + "\"}}\n"
        try put(#"{"type":"session_meta","payload":{"id":"big"}}"# + "\n"
                + #"{"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_started"}}"# + "\n"
                + String(repeating: line, count: 32_000), at: file)
        let reader = CodexRolloutReader(sessionsDirectory: sessions)
        var started = Date()
        try require(reader.signals(now: Date()).first?.phase == .working, "first read")
        try require(-started.timeIntervalSinceNow < 3, "first read took \(-started.timeIntervalSinceNow) s")

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        started = Date()
        for _ in 0..<200 {
            try handle.write(contentsOf: Data(line.utf8))
            try require(reader.signals(now: Date()).first?.phase == .working, "while appending")
        }
        try require(-started.timeIntervalSinceNow < 2, "200 appends took \(-started.timeIntervalSinceNow) s")
    }
}

// MARK: - Runner

let tests: [(id: String, body: () throws -> Void)] = [
    ("IN-01 paths and event lists", IN01_pathsAndEventLists),
    ("IN-02 fresh install format", IN02_freshInstallWritesContractFormat),
    ("IN-03 keeps other settings", IN03_installKeepsOtherSettingsAndHooks),
    ("IN-04 no duplicates", IN04_repeatedInstallDoesNotDuplicate),
    ("IN-05 uninstall restores", IN05_uninstallRestoresOtherContent),
    ("IN-06 removes emptied structures", IN06_uninstallRemovesEmptiedStructures),
    ("IN-07 removes only own commands", IN07_uninstallOnlyRemovesOwnCommands),
    ("IN-08 isInstalled", IN08_isInstalledFollowsState),
    ("IN-09 uninstall without config", IN09_uninstallWithoutConfigCreatesNothing),
    ("IN-10 invalid config untouched", IN10_invalidConfigThrowsAndIsUntouched),
    ("IN-11 backup", IN11_backupHoldsThePreviousContent),
    ("IN-12 permissions preserved", IN12_permissionsArePreserved),
    ("IN-13 new config 0600", IN13_newConfigIs0600),
    ("IN-14 symlink target", IN14_symlinkedConfigWritesToTarget),
    ("IN-15 spaces and quotes", IN15_pathsWithSpacesAndQuotesRunUnderShC),
    ("IN-16 missing script is silent", IN16_commandIsSilentWhenScriptIsGone),
    ("SH-01 allowed fields", SH01_recordsOnlyTheAllowedFields),
    ("SH-02 no conversation content", SH02_neverStoresConversationContent),
    ("SH-03 large input", SH03_largeInputIsHandledQuickly),
    ("SH-04 session id validation", SH04_sessionIDIsValidated),
    ("SH-05 notification filter", SH05_notificationTypesAreFiltered),
    ("SH-06 ignore variable", SH06_ignoreVariableSuppressesWrites),
    ("SH-07 null values", SH07_nullValuesAreAccepted),
    ("SH-08 exit status and stdout", SH08_exitStatusAndStdout),
    ("SH-09 unwritable events dir", SH09_unwritableEventsDirectoryStillExitsZero),
    ("SH-10 atomic write", SH10_writesAtomically),
    ("SH-11 permissions", SH11_permissions),
    ("SH-12 script to store", SH12_scriptOutputIsReadByTheStore),
    ("ES-01 event to phase table", ES01_eventToPhaseTable),
    ("ES-02 dates and sessions", ES02_datesAndSessionNames),
    ("ES-03 bad files ignored", ES03_badFilesAreIgnored),
    ("ES-04 prune", ES04_pruneRemovesOnlyOldEvents),
    ("RR-01 lifecycle mapping", RR01_lifecycleEventsMapToPhases),
    ("RR-02 last event wins", RR02_lastLifecycleEventWins),
    ("RR-03 id fallback", RR03_sessionFallsBackToID),
    ("RR-04 recursive search", RR04_searchesRecursivelyForRolloutFilesOnly),
    ("RR-05 decoy text", RR05_textMentioningEventsIsNotMisread),
    ("RR-06 large file", RR06_findsEventFarFromTheEndOfALargeFile),
    ("RR-07 appended content", RR07_appendedContentUpdatesTheState),
    ("RR-08 half line", RR08_halfLinesAreIgnored),
    ("RR-09 rescan interval", RR09_noNewScanWithinTheInterval),
    ("RR-10 24 hour boundary", RR10_onlyFilesWithin24Hours),
    ("RR-11 no lifecycle event", RR11_filesWithoutLifecycleEventsReturnNothing),
    ("RS-01 timeout boundaries", RS01_timeoutBoundaries),
    ("RS-02 30 second window", RS02_terminalEventsLastThirtySeconds),
    ("RS-03 lastActivity", RS03_ageIsMeasuredFromLastActivity),
    ("RS-04 five second exception", RS04_hooksBeatRolloutUnlessRolloutIsMoreThanFiveSecondsNewer),
    ("RS-05 expired hook", RS05_expiredHookFallsBackToRollout),
    ("RS-06 hook end beats stale start", RS06_hookTerminalOverridesStaleTaskStarted),
    ("RS-07 session key", RS07_sessionsAreKeyedByToolAndSession),
    ("RS-08 priority", RS08_activeSessionsUseHighestPriority),
    ("RS-09 latest end", RS09_latestEndDecidesCompletion),
    ("CB-01 active", CB01_activeBeatsAccessibility),
    ("CB-02 ended", CB02_endedKeepsOnlyBusyAccessibility),
    ("CB-03 none", CB03_noOpinionFollowsAccessibility),
    ("WR-01 AppMonitor wiring", WR01_appMonitorUsesTheNewSources),
    ("WR-02 install only from button", WR02_installOnlyFromTheInstallButton),
    ("WR-03 dashboard panel", WR03_dashboardShowsTheHooksPanel),
    ("IN-17 dangling symlink kept", IN17_danglingSymlinkIsNotReplaced),
    ("SH-13 unusual escapes", SH13_unusualEscapesStillRecord),
    ("SH-14 hostile values and links", SH14_hostileValuesAndLinksStayContained),
    ("SH-15 concurrent mixed events", SH15_concurrentMixedEventsNeverCorrupt),
    ("RR-12 multi-megabyte speed", RR12_multiMegabyteFilesStayFast)
]

var failed = 0
for (id, body) in tests {
    do {
        try body()
        print("  PASS  \(id)")
    } catch {
        failed += 1
        print("  FAIL  \(id): \(String(describing: error).prefix(400))")
    }
}
print("Hook state verification: \(tests.count) tests, \(failed) failed")
exit(failed == 0 ? 0 : 1)
