import Foundation

/// Adds a statusLine to Claude Code that saves the `rate_limits` field for this
/// app and then runs whatever statusLine the user already had, with the same
/// stdin, output and exit code. Removing it restores the original setting.
/// Only called from the install/remove buttons.
struct ClaudeStatuslineBridge {
    enum BridgeError: Error, LocalizedError {
        case invalidSettings
        case alreadyWrapped
        case otherBuildInstalled

        var errorDescription: String? {
            switch self {
            case .invalidSettings: return "settings.json 不是有效的 JSON 物件，未做任何修改"
            case .alreadyWrapped: return "目前的 statusLine 已經呼叫橋接腳本，未做任何修改"
            case .otherBuildInstalled:
                return "另一版 AI Status Light 已安裝橋接，請先在該版移除。未做任何修改"
            }
        }
    }

    private let settingsURL: URL
    private let supportDirectory: URL
    let scriptURL: URL
    let dataURL: URL
    private let originalURL: URL
    private let originalCommandURL: URL

    init(settingsURL: URL, supportDirectory: URL) {
        self.settingsURL = settingsURL
        self.supportDirectory = supportDirectory
        scriptURL = supportDirectory.appendingPathComponent("statusline-bridge.sh")
        dataURL = supportDirectory.appendingPathComponent("claude-rate-limits.json")
        originalURL = supportDirectory.appendingPathComponent("statusline-original.json")
        originalCommandURL = supportDirectory.appendingPathComponent("statusline-original-command")
    }

    private var command: String { Self.shellQuoted(scriptURL.path) }

    func isInstalled() -> Bool {
        guard let settings = try? readSettings() else { return false }
        return (settings["statusLine"] as? [String: Any])?["command"] as? String == command
    }

    func install() throws {
        var settings = try readSettings()
        let existing = settings["statusLine"]
        if existing != nil, !(existing is [String: Any]) { throw BridgeError.invalidSettings }
        var statusLine = existing as? [String: Any] ?? [:]
        let existingCommand = statusLine["command"] as? String
        let installed = existingCommand == command
        if !installed, existingCommand?.contains(scriptURL.path) == true {
            throw BridgeError.alreadyWrapped
        }
        // Each build would wrap the other's script and they could end up calling
        // each other forever, so only one build holds the bridge at a time.
        if !installed, existingCommand?.contains("AI Status Light/statusline-bridge.sh") == true {
            throw BridgeError.otherBuildInstalled
        }

        try FileManager.default.createDirectory(
            at: supportDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try write(Data(script.utf8), to: scriptURL, mode: 0o700)
        if installed { return }

        let original: [String: Any] = existing.map { ["statusLine": $0] } ?? [:]
        try write(try JSONSerialization.data(withJSONObject: original), to: originalURL, mode: 0o600)
        try write(Data((existingCommand ?? "").utf8), to: originalCommandURL, mode: 0o600)

        statusLine["type"] = "command"
        statusLine["command"] = command
        settings["statusLine"] = statusLine
        try writeSettings(settings)
    }

    /// Leaves a statusLine the user has since replaced untouched. Returns false
    /// when the saved original is gone: the bridge is still removed, but the
    /// previous statusLine could not be restored.
    @discardableResult
    func uninstall() throws -> Bool {
        var settings = try readSettings()
        guard (settings["statusLine"] as? [String: Any])?["command"] as? String == command else {
            return true
        }
        let original = (try? Data(contentsOf: originalURL))
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        settings["statusLine"] = original?["statusLine"]
        try writeSettings(settings)
        for url in [scriptURL, originalURL, originalCommandURL, dataURL] {
            try? FileManager.default.removeItem(at: url)
        }
        return original != nil
    }

    /// A missing file is an empty configuration; anything unreadable is refused.
    private func readSettings() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return [:] }
        let data = try Data(contentsOf: settingsURL)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw BridgeError.invalidSettings
        }
        return object
    }

    private func writeSettings(_ settings: [String: Any]) throws {
        let data = try JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        // Write through a symlink (dotfile setups) and keep the file's mode.
        var target = settingsURL.resolvingSymlinksInPath()
        // A link whose target does not exist yet is left unresolved above.
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: target.path) {
            target = URL(fileURLWithPath: destination, relativeTo: target.deletingLastPathComponent())
                .standardizedFileURL
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: target.path)
        let mode = (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try write(data, to: target, mode: mode_t(mode))
    }

    /// New file with the final mode, then an atomic rename over the destination.
    private func write(_ data: Data, to url: URL, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".aisl-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            guard fchmod(descriptor, mode) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Uses only tools that ship with macOS. The session JSON is held in a
    /// private temporary file that is unlinked before the original command runs.
    private var script: String {
        """
        #!/bin/sh
        # AI Status Light statusline bridge. Remove it with the button in the app.
        dir=\(Self.shellQuoted(supportDirectory.path))

        run_original() {
          [ -s "$dir/statusline-original-command" ] || exit 0
          exec /bin/sh -c "$(/bin/cat "$dir/statusline-original-command")"
        }

        input=$(/usr/bin/mktemp "${TMPDIR:-/tmp}/aisl-statusline.XXXXXX") || run_original
        trap '/bin/rm -f "$input"' EXIT
        trap 'exit 1' HUP INT TERM
        /bin/cat > "$input"

        (
          umask 077
          limits=$(/usr/bin/plutil -extract rate_limits json -o - "$input") || exit 0
          out=$(/usr/bin/mktemp "$dir/.rate-limits.XXXXXX") || exit 0
          printf '{"captured_at":%s,"rate_limits":%s}\\n' "$(/bin/date +%s)" "$limits" > "$out" &&
            /bin/mv -f "$out" "$dir/claude-rate-limits.json" || /bin/rm -f "$out"
        ) >/dev/null 2>&1

        exec < "$input"
        /bin/rm -f "$input"
        trap - EXIT HUP INT TERM
        run_original

        """
    }
}
