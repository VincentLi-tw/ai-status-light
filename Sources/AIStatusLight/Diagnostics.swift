import Foundation

// Optional troubleshooting report. It is off by default and must never contain
// raw Accessibility text (button labels, conversation titles, message text).
// See docs/test-specs/diagnostics-privacy.md.

struct DiagnosticsSettings {
    static let enabledKey = "diagnosticsEnabled"

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }
}

enum DiagnosticKeyword: String, Codable, CaseIterable {
    case respond, response, think, generat, finish, stop
    case respondZh = "回應"
    case answerZh = "回答"
    case thinkZh = "思考"
    case generateZh = "生成"
    case produceZh = "產生"
    case finishZh = "完成"
    case stopZh = "停止"
}

enum DiagnosticLocalSignal: String, Codable, CaseIterable {
    case chatGPTTurnInProgress
    case claudeWaitingForInput
    case claudeTurnInProgress
}

struct DiagnosticAppReport: Codable, Equatable {
    let app: AIApp
    let state: ActivityState
    let keywordHits: [DiagnosticKeyword]
    let localSignals: [DiagnosticLocalSignal]
}

struct DiagnosticReport: Codable, Equatable {
    let apps: [DiagnosticAppReport]
    let observedAt: Date
}

enum DiagnosticsBuilder {
    /// The only place that sees raw Accessibility text. Its output is limited
    /// to the fixed vocabulary above.
    static func makeAppReport(
        app: AIApp,
        state: ActivityState,
        probes: [UIProbe],
        localSignals: [DiagnosticLocalSignal]
    ) -> DiagnosticAppReport {
        let texts = probes.map { $0.text.lowercased() }
        let hits = DiagnosticKeyword.allCases.filter { keyword in
            texts.contains { $0.contains(keyword.rawValue) }
        }
        return DiagnosticAppReport(
            app: app,
            state: state,
            keywordHits: hits,
            localSignals: localSignals
        )
    }
}

struct DiagnosticsWriter {
    static let directoryName = AppVariant.current.name
    static let fileName = "diagnostics.json"

    static var defaultRootURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// Written by earlier versions with raw text and mode 0644.
    static var defaultLegacyFileURL: URL {
        URL(fileURLWithPath: "/tmp/ai-status-light-diagnostics.json")
    }

    private let settings: DiagnosticsSettings
    private let directoryURL: URL
    private let legacyFileURL: URL
    let fileURL: URL

    init(settings: DiagnosticsSettings, rootURL: URL, legacyFileURL: URL) {
        self.settings = settings
        self.legacyFileURL = legacyFileURL
        directoryURL = rootURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        fileURL = directoryURL.appendingPathComponent(Self.fileName)
    }

    func publishDiagnostics(_ report: DiagnosticReport) {
        guard settings.isEnabled, prepareDirectory() else { return }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return }
        replaceFile(with: data)
    }

    func setEnabled(_ enabled: Bool) {
        settings.isEnabled = enabled
        if !enabled { removeReport() }
    }

    func removeStaleFiles() {
        // unlink removes a symlink itself, never its target.
        unlink(legacyFileURL.path)
        if !settings.isEnabled { removeReport() }
    }

    private func removeReport() {
        guard isRealDirectory() else { return }
        unlink(fileURL.path)
    }

    private func isRealDirectory() -> Bool {
        var info = stat()
        return lstat(directoryURL.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private func prepareDirectory() -> Bool {
        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard isRealDirectory() else { return false }
        return chmod(directoryURL.path, 0o700) == 0
    }

    /// Writes to a new 0600 file and renames it over the destination, so the
    /// report is never readable by others and a symlink is never followed.
    private func replaceFile(with data: Data) {
        let temporaryPath = directoryURL
            .appendingPathComponent(".\(Self.fileName).\(UUID().uuidString)")
            .path
        let descriptor = open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            guard fchmod(descriptor, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporaryPath, fileURL.path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            unlink(temporaryPath)
        }
    }
}
