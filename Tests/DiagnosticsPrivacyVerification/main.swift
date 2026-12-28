// Spec: docs/test-specs/diagnostics-privacy.md
//
// Every test works inside its own temporary directory. The UserDefaults suite
// is an absolute path inside that directory, so its plist never reaches
// ~/Library/Preferences. No test may touch the real Home, Application Support,
// /tmp/ai-status-light-diagnostics.json or UserDefaults.standard.
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
}

let fileManager = FileManager.default
let projectDirectory = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : fileManager.currentDirectoryPath
)

final class Sandbox {
    let directory: URL
    let rootURL: URL
    let legacyURL: URL
    let suiteName: String
    let defaults: UserDefaults

    init() throws {
        directory = fileManager.temporaryDirectory
            .appendingPathComponent("aisl-diagnostics-tests-\(UUID().uuidString)", isDirectory: true)
        rootURL = directory.appendingPathComponent("Application Support", isDirectory: true)
        legacyURL = directory.appendingPathComponent("legacy-diagnostics.json")
        suiteName = directory.appendingPathComponent("defaults").path
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw Failure(description: "Could not create isolated UserDefaults suite")
        }
        self.defaults = defaults
    }

    var settings: DiagnosticsSettings { DiagnosticsSettings(defaults: defaults) }

    var writer: DiagnosticsWriter {
        DiagnosticsWriter(settings: settings, rootURL: rootURL, legacyFileURL: legacyURL)
    }

    var appDirectory: URL { rootURL.appendingPathComponent("AI Status Light", isDirectory: true) }
    var expectedFile: URL { appDirectory.appendingPathComponent("diagnostics.json") }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? fileManager.removeItem(at: directory)
    }
}

func withSandbox(_ body: (Sandbox) throws -> Void) throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanUp() }
    try body(sandbox)
}

// MARK: - File helpers (lstat based, so symlinks are never followed silently)

func info(_ url: URL) -> stat? {
    var result = stat()
    return lstat(url.path, &result) == 0 ? result : nil
}

func exists(_ url: URL) -> Bool { info(url) != nil }

func mode(_ url: URL) -> Int { info(url).map { Int($0.st_mode & 0o7777) } ?? -1 }

func isRegularFile(_ url: URL) -> Bool {
    info(url).map { $0.st_mode & S_IFMT == S_IFREG } ?? false
}

func isSymlink(_ url: URL) -> Bool {
    info(url).map { $0.st_mode & S_IFMT == S_IFLNK } ?? false
}

func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

func put(_ contents: String, at url: URL, mode: Int = 0o644) throws {
    try contents.write(to: url, atomically: false, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

// MARK: - Fixtures

let sentinels = [
    "SENTINELTITLE", "SENTINELBUTTON", "SENTINELRAW", "哨兵對話標題", "王小明薪資"
]

let sentinelProbes = [
    UIProbe(role: "AXButton", text: "Idle SENTINELTITLE how to stop generating button", enabled: true),
    UIProbe(role: "AXButton", text: "SENTINELBUTTON Stop response", enabled: true),
    UIProbe(role: "AXStaticText", text: "SENTINELRAW Claude is thinking", enabled: nil),
    UIProbe(role: "AXStaticText", text: "哨兵對話標題：請回應王小明薪資", enabled: nil)
]

func sentinelReport(state: ActivityState = .generating) -> DiagnosticReport {
    DiagnosticReport(
        apps: [DiagnosticsBuilder.makeAppReport(
            app: .claude,
            state: state,
            probes: sentinelProbes,
            localSignals: [.claudeTurnInProgress]
        )],
        observedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
}

/// Enables diagnostics, writes once and confirms the file is really there, so
/// no test about absence or safety can pass just because nothing ever writes.
@discardableResult
func enableAndWrite(_ sandbox: Sandbox) throws -> URL {
    let writer = sandbox.writer
    writer.setEnabled(true)
    writer.publishDiagnostics(sentinelReport())
    try require(isRegularFile(sandbox.expectedFile), "Enabled writer must create diagnostics.json")
    return sandbox.expectedFile
}

func source(_ relativePath: String) throws -> String {
    try String(contentsOf: projectDirectory.appendingPathComponent(relativePath), encoding: .utf8)
}

// MARK: - Tests

var tests: [(name: String, body: () throws -> Void)] = []
func test(_ name: String, _ body: @escaping () throws -> Void) { tests.append((name, body)) }

test("default is disabled") {
    try withSandbox { sandbox in
        try require(!sandbox.settings.isEnabled, "A fresh suite must report diagnostics disabled")
    }
}

test("setting persists in the injected suite") {
    try withSandbox { sandbox in
        sandbox.settings.isEnabled = true
        try require(sandbox.settings.isEnabled, "Enabled must persist")
        try require(
            sandbox.defaults.bool(forKey: DiagnosticsSettings.enabledKey),
            "Value must be stored under enabledKey in the injected suite"
        )
        sandbox.settings.isEnabled = false
        try require(!sandbox.settings.isEnabled, "Disabled must persist")
    }
}

test("disabled writes nothing") {
    try withSandbox { sandbox in
        sandbox.writer.publishDiagnostics(sentinelReport())
        try require(!exists(sandbox.expectedFile), "Default-off writer must not create the file")
        try require(!exists(sandbox.appDirectory), "Default-off writer must not create the directory")
        try enableAndWrite(sandbox)
    }
}

test("builder records keyword hits and state only") {
    let report = DiagnosticsBuilder.makeAppReport(
        app: .claude, state: .generating, probes: sentinelProbes, localSignals: []
    )
    try require(report.app == .claude && report.state == .generating, "App and state must be kept")
    try require(
        report.keywordHits == [.response, .think, .generat, .stop, .respondZh],
        "Hits must be distinct and in allCases order, got \(report.keywordHits.map(\.rawValue))"
    )
}

test("builder covers the vocabulary and local signals") {
    let probes = DiagnosticKeyword.allCases.reversed().map {
        UIProbe(role: "AXStaticText", text: "x \($0.rawValue.uppercased()) x", enabled: nil)
    }
    let all = DiagnosticsBuilder.makeAppReport(
        app: .chatGPT, state: .idle, probes: probes + probes,
        localSignals: [.chatGPTTurnInProgress, .claudeWaitingForInput]
    )
    try require(all.keywordHits == DiagnosticKeyword.allCases, "Every keyword, once, case-insensitive")
    try require(
        all.localSignals == [.chatGPTTurnInProgress, .claudeWaitingForInput],
        "Local signals must be passed through"
    )
    let none = DiagnosticsBuilder.makeAppReport(
        app: .chatGPT, state: .notRunning, probes: [], localSignals: []
    )
    try require(none.keywordHits.isEmpty && none.localSignals.isEmpty, "No probes means no hits")
}

test("written file contains no raw AX text") {
    try withSandbox { sandbox in
        let contents = text(try enableAndWrite(sandbox))
        try require(contents.contains("generating"), "State must be present")
        try require(contents.contains("claudeTurnInProgress"), "Local signal must be present")
        for sentinel in sentinels + ["AXButton", "AXStaticText", "Claude is thinking"] {
            try require(!contents.contains(sentinel), "Raw AX text leaked: \(sentinel)")
        }
    }
}

test("written file has exactly the allowed keys") {
    try withSandbox { sandbox in
        let data = try Data(contentsOf: try enableAndWrite(sandbox))
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        try require(Set(root.keys) == ["apps", "observedAt"], "Unexpected top-level keys: \(root.keys)")
        let app = (root["apps"] as? [[String: Any]])?.first ?? [:]
        try require(
            Set(app.keys) == ["app", "state", "keywordHits", "localSignals"],
            "Unexpected per-app keys: \(app.keys.sorted())"
        )
    }
}

test("default location is Application Support") {
    let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try require(DiagnosticsWriter.directoryName == "AI Status Light", "Wrong directory name")
    try require(DiagnosticsWriter.fileName == "diagnostics.json", "Wrong file name")
    try require(
        DiagnosticsWriter.defaultRootURL.standardizedFileURL.path == support.standardizedFileURL.path,
        "Default root must be Application Support"
    )
    try require(
        DiagnosticsWriter.defaultLegacyFileURL.path == "/tmp/ai-status-light-diagnostics.json",
        "Default legacy path must be the old /tmp file"
    )
    try withSandbox { sandbox in
        try require(
            sandbox.writer.fileURL.standardizedFileURL.path
                == sandbox.expectedFile.standardizedFileURL.path,
            "fileURL must be <root>/AI Status Light/diagnostics.json"
        )
    }
}

test("file is 0600 and directory is 0700") {
    try withSandbox { sandbox in
        let file = try enableAndWrite(sandbox)
        try require(mode(file) == 0o600, "File mode is \(String(mode(file), radix: 8))")
        try require(
            mode(sandbox.appDirectory) == 0o700,
            "Directory mode is \(String(mode(sandbox.appDirectory), radix: 8))"
        )
    }
}

test("existing 0644 file and 0755 directory are tightened") {
    try withSandbox { sandbox in
        try fileManager.createDirectory(
            at: sandbox.appDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: sandbox.appDirectory.path
        )
        try put("OLD", at: sandbox.expectedFile)
        try enableAndWrite(sandbox)
        try require(text(sandbox.expectedFile) != "OLD", "File must be rewritten")
        try require(mode(sandbox.expectedFile) == 0o600, "Old 0644 file must become 0600")
        try require(mode(sandbox.appDirectory) == 0o700, "Old 0755 directory must become 0700")
    }
}

test("writes atomically") {
    try withSandbox { sandbox in
        try fileManager.createDirectory(at: sandbox.appDirectory, withIntermediateDirectories: true)
        try put("OLD", at: sandbox.expectedFile, mode: 0o600)
        let witness = sandbox.directory.appendingPathComponent("witness")
        try fileManager.linkItem(at: sandbox.expectedFile, to: witness)

        try enableAndWrite(sandbox)

        try require(text(witness) == "OLD", "Old inode was modified in place")
        try require(text(sandbox.expectedFile) != "OLD", "Destination must hold the new report")
        try require(
            try fileManager.contentsOfDirectory(atPath: sandbox.appDirectory.path)
                == ["diagnostics.json"],
            "No temporary files may remain"
        )
    }
}

test("file symlink is not followed") {
    try withSandbox { sandbox in
        try fileManager.createDirectory(at: sandbox.appDirectory, withIntermediateDirectories: true)
        let victim = sandbox.directory.appendingPathComponent("victim.txt")
        try put("VICTIM", at: victim)
        try fileManager.createSymbolicLink(at: sandbox.expectedFile, withDestinationURL: victim)

        try enableAndWrite(sandbox)

        try require(text(victim) == "VICTIM" && mode(victim) == 0o644, "Symlink target was touched")
        try require(!isSymlink(sandbox.expectedFile), "Link must be replaced by a regular file")
    }
}

test("directory symlink is refused") {
    // Positive control: the same writer works when the directory is not a link.
    try withSandbox { try enableAndWrite($0) }

    try withSandbox { sandbox in
        let elsewhere = sandbox.directory.appendingPathComponent("elsewhere", isDirectory: true)
        try fileManager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: elsewhere.path)
        try fileManager.createDirectory(at: sandbox.rootURL, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: sandbox.appDirectory, withDestinationURL: elsewhere)

        let writer = sandbox.writer
        writer.setEnabled(true)
        writer.publishDiagnostics(sentinelReport())
        try require(
            try fileManager.contentsOfDirectory(atPath: elsewhere.path).isEmpty,
            "Wrote through a directory symlink"
        )
        try require(mode(elsewhere) == 0o755, "Changed permissions through a directory symlink")

        let foreign = elsewhere.appendingPathComponent("diagnostics.json")
        try put("FOREIGN", at: foreign)
        writer.setEnabled(false)
        writer.removeStaleFiles()
        try require(text(foreign) == "FOREIGN", "Deleted through a directory symlink")
    }
}

test("legacy file is removed at startup") {
    for enabled in [false, true] {
        try withSandbox { sandbox in
            try put("LEGACY", at: sandbox.legacyURL)
            sandbox.settings.isEnabled = enabled
            sandbox.writer.removeStaleFiles()
            try require(!exists(sandbox.legacyURL), "Legacy file must go (enabled: \(enabled))")
            sandbox.writer.removeStaleFiles()  // already gone: must be harmless
        }
    }
}

test("legacy symlink is removed but its target is kept") {
    try withSandbox { sandbox in
        let victim = sandbox.directory.appendingPathComponent("victim.txt")
        try put("VICTIM", at: victim)
        try fileManager.createSymbolicLink(at: sandbox.legacyURL, withDestinationURL: victim)
        sandbox.writer.removeStaleFiles()
        try require(!exists(sandbox.legacyURL), "Legacy link must be removed")
        try require(text(victim) == "VICTIM", "Link target must survive")
    }
}

test("startup removes a leftover report only when disabled") {
    try withSandbox { sandbox in
        let file = try enableAndWrite(sandbox)
        sandbox.writer.removeStaleFiles()
        try require(exists(file), "Enabled: startup must keep the current report")
        sandbox.settings.isEnabled = false
        sandbox.writer.removeStaleFiles()
        try require(!exists(file), "Disabled: startup must delete the leftover report")
    }
}

test("turning diagnostics off deletes the file") {
    try withSandbox { sandbox in
        let file = try enableAndWrite(sandbox)
        sandbox.writer.setEnabled(false)
        try require(!sandbox.settings.isEnabled, "setEnabled(false) must persist")
        try require(!exists(file), "Turning off must delete the report")
        sandbox.writer.publishDiagnostics(sentinelReport())
        try require(!exists(file), "No rewrite while off")
    }
}

// Wiring checks. AppMonitor and the SwiftUI views cannot be instantiated safely
// (timers, Accessibility, Keychain, network), so these inspect source text.

test("AppMonitor uses the sanitized pipeline") {
    let monitor = try source("Sources/AIStatusLight/AppMonitor.swift")
    for required in [
        "DiagnosticsBuilder.makeAppReport", "DiagnosticsWriter", "diagnosticsEnabled",
        "setEnabled(", "removeStaleFiles()"
    ] {
        try require(monitor.contains(required), "AppMonitor is missing \(required)")
    }
}

test("settings UI has a diagnostics toggle") {
    try require(
        try source("Sources/AIStatusLight/DashboardView.swift")
            .contains("$monitor.diagnosticsEnabled"),
        "DashboardView has no toggle bound to diagnosticsEnabled"
    )
}

test("raw diagnostics pipeline is gone") {
    let monitor = try source("Sources/AIStatusLight/AppMonitor.swift")
    let output = try source("Sources/AIStatusLight/StatusOutput.swift")
    let models = try source("Sources/AIStatusLight/Models.swift")
    try require(!output.contains("publishDiagnostics"), "StatusOutput still publishes diagnostics")
    try require(!output.contains("ai-status-light-diagnostics"), "StatusOutput still names the /tmp file")
    try require(!models.contains("DiagnosticAppReading"), "Raw-text model still exists")
    try require(!monitor.contains("DiagnosticPayload"), "AppMonitor still builds the raw payload")
}

test("README documents the new behaviour") {
    let readme = try source("README.md")
    try require(!readme.contains("ai-status-light-diagnostics"), "README still names the /tmp file")
    try require(
        readme.contains("Application Support/AI Status Light/diagnostics.json"),
        "README must give the new path"
    )
    try require(
        readme.components(separatedBy: .newlines)
            .contains { $0.contains("診斷") && $0.contains("預設關閉") },
        "README must say on one line that 診斷 output is 預設關閉"
    )
}

// MARK: - Runner

var failed = 0
for (name, body) in tests {
    do {
        try body()
        print("  PASS  \(name)")
    } catch {
        failed += 1
        print("  FAIL  \(name): \(error)")
    }
}
print("Diagnostics privacy verification: \(tests.count) tests, \(failed) failed")
exit(failed == 0 ? 0 : 1)
