import Foundation

/// Adds and removes this app's hooks in Claude Code and Codex. Installation is
/// additive: other people's hooks and settings are left as they are.
struct HookInstaller {
    enum InstallError: LocalizedError {
        case invalidConfig(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidConfig(let path): return "設定檔格式無法辨識，未做任何修改：\(path)"
            case .writeFailed(let path): return "無法寫入：\(path)"
            }
        }
    }

    let homeDirectory: URL
    let supportDirectory: URL

    init(homeDirectory: URL, supportDirectory: URL) {
        self.homeDirectory = homeDirectory
        self.supportDirectory = supportDirectory
    }

    static var defaultSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppVariant.current.name, isDirectory: true)
    }

    /// Identifies our commands, including ones left by an older location. The
    /// leading slash keeps "AI Status Light" from matching the TEST build's.
    private var marker: String { "/\(supportDirectory.lastPathComponent)/hook.sh" }

    var scriptURL: URL { supportDirectory.appendingPathComponent("hook.sh") }
    var eventsDirectory: URL { supportDirectory.appendingPathComponent("hook-events", isDirectory: true) }

    func configURL(for tool: AgentTool) -> URL {
        switch tool {
        case .claude: return homeDirectory.appendingPathComponent(".claude/settings.json")
        case .codex: return homeDirectory.appendingPathComponent(".codex/hooks.json")
        }
    }

    static func events(for tool: AgentTool) -> [String] {
        switch tool {
        case .claude:
            return [
                "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd"
            ]
        case .codex:
            return [
                "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop",
                "Interrupt", "SessionEnd"
            ]
        }
    }

    func isInstalled(_ tool: AgentTool) -> Bool {
        guard let config = try? readConfig(configURL(for: tool)),
              let hooks = config.root["hooks"] as? [String: Any] else { return false }
        return Self.events(for: tool).allSatisfy { event in
            (hooks[event] as? [Any] ?? []).contains { group in
                ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains(where: isOurs)
            }
        }
    }

    func install(_ tool: AgentTool) throws {
        let url = configURL(for: tool)
        let config = try readConfig(url)  // validate before writing anything
        try writeScript()

        var root = config.root
        var hooks = removingOurHooks(from: root["hooks"] as? [String: Any] ?? [:])
        let script = Self.quoted(scriptURL.path)
        let command = "if [ -f \(script) ]; then /bin/sh \(script) \(tool.rawValue); fi"
        for event in Self.events(for: tool) {
            let shortTimeout = tool == .codex && (event == "Interrupt" || event == "SessionEnd")
            let handler: [String: Any] = [
                "type": "command", "command": command, "timeout": shortTimeout ? 3 : 5
            ]
            hooks[event] = (hooks[event] as? [Any] ?? []) + [["hooks": [handler]]]
        }
        root["hooks"] = hooks
        try writeConfig(root, to: url, previous: config)
    }

    func uninstall(_ tool: AgentTool) throws {
        let url = configURL(for: tool)
        let config = try readConfig(url)
        guard config.data != nil, let hooks = config.root["hooks"] as? [String: Any] else { return }
        let remaining = removingOurHooks(from: hooks)
        guard !NSDictionary(dictionary: remaining).isEqual(to: hooks) else { return }

        var root = config.root
        root["hooks"] = remaining.isEmpty ? nil : remaining
        try writeConfig(root, to: url, previous: config)
    }

    // MARK: - Config files

    private struct Config {
        let root: [String: Any]
        /// nil when the file does not exist.
        let data: Data?
        let mode: mode_t
    }

    private func readConfig(_ url: URL) throws -> Config {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return Config(root: [:], data: nil, mode: 0o600)
        }
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Self.hasValidHooks(root)
        else { throw InstallError.invalidConfig(url.path) }
        return Config(root: root, data: data, mode: info.st_mode & 0o7777)
    }

    private static func hasValidHooks(_ root: [String: Any]) -> Bool {
        guard let value = root["hooks"] else { return true }
        guard let hooks = value as? [String: Any] else { return false }
        return hooks.values.allSatisfy { $0 is [Any] }
    }

    private func writeConfig(_ root: [String: Any], to url: URL, previous: Config) throws {
        // Write through a symlinked settings file (dotfiles) instead of replacing it.
        let target = url.resolvingSymlinksInPath()
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
        if isLink, previous.data == nil {
            // A dangling link: writing would replace the link with a plain file.
            throw InstallError.writeFailed(url.path)
        }
        let data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try? FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let old = previous.data {
            try replace(url.appendingPathExtension("aisl-backup"), with: old, mode: previous.mode)
        }
        try replace(target, with: data, mode: previous.mode)
    }

    /// Atomic replace through a private temporary file with the final mode.
    private func replace(_ url: URL, with data: Data, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw InstallError.writeFailed(url.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            guard fchmod(descriptor, mode) == 0 else { throw InstallError.writeFailed(url.path) }
            try handle.close()
            guard rename(temporary, url.path) == 0 else { throw InstallError.writeFailed(url.path) }
        } catch {
            unlink(temporary)
            throw error
        }
    }

    // MARK: - Hook entries

    private func isOurs(_ handler: Any) -> Bool {
        ((handler as? [String: Any])?["command"] as? String)?.contains(marker) == true
    }

    /// Drops our handlers, plus any group or event that becomes empty because of that.
    private func removingOurHooks(from hooks: [String: Any]) -> [String: Any] {
        var result = hooks
        for (event, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            var changed = false
            let kept: [Any] = groups.compactMap { group in
                guard var object = group as? [String: Any],
                      let handlers = object["hooks"] as? [Any],
                      handlers.contains(where: isOurs) else { return group }
                changed = true
                let others = handlers.filter { !isOurs($0) }
                guard !others.isEmpty else { return nil }
                object["hooks"] = others
                return object
            }
            if changed { result[event] = kept.isEmpty ? nil : kept }
        }
        return result
    }

    // MARK: - Script

    private static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func writeScript() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let script = Self.script(eventsDirectory: Self.quoted(eventsDirectory.path))
        try replace(scriptURL, with: Data(script.utf8), mode: 0o700)
    }

    /// Records only the event name, tool name, notification type, interrupt flag
    /// and time. Prompts, tool input and paths are never written anywhere.
    private static func script(eventsDirectory: String) -> String {
        #"""
        #!/bin/sh
        # Generated by AI Status Light. Always exits 0 so it never blocks the agent.
        export LC_ALL=C
        umask 077
        tool=$1
        dir=__EVENTS_DIRECTORY__
        # plutil rejects a whole document over an escaped NUL or a lone surrogate, so
        # blank out escapes first. None of the recorded fields needs them.
        input=$(sed -e 's/\\\\/??/g' -e 's/\\u[0-9a-fA-F]\{4\}/?/g')

        # field NAME TYPE: the top-level value, or nothing if missing or another type.
        field() {
            printf '%s' "$input" | /usr/bin/plutil -extract "$1" raw -expect "$2" -o - - 2>/dev/null && printf x
        }
        # text NAME: a string value in $value, keeping any newline inside it.
        text() {
            value=$(field "$1" string) || value=
            value=${value%x}
            value=${value%?}
        }

        text hook_event_name
        event=$value
        # Codex expects JSON from a Stop hook; an empty object changes nothing.
        if [ "$tool" = codex ] && [ "$event" = Stop ]; then echo '{}'; fi
        [ -z "$AI_STATUS_LIGHT_IGNORE" ] || exit 0

        case $event in
            UserPromptSubmit|PreToolUse|PostToolUse|PostToolUseFailure|PermissionRequest|Notification|Stop|StopFailure|Interrupt|SessionEnd) ;;
            *) exit 0 ;;
        esac

        text session_id
        session=$value
        case $session in ''|*[!A-Za-z0-9_-]*) exit 0 ;; esac
        [ ${#session} -le 128 ] || exit 0

        text notification_type
        notification=$value
        case $notification in *[!A-Za-z0-9_]*) notification= ;; esac
        if [ "$event" = Notification ]; then
            case $notification in
                permission_prompt|idle_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input|elicitation_complete|elicitation_response) ;;
                *) exit 0 ;;
            esac
        fi

        text tool_name
        name=$value
        case $name in *[!A-Za-z0-9_.:-]*) name= ;; esac
        interrupt=$(field is_interrupt bool) || interrupt=

        record="{\"event\":\"$event\",\"time\":$(date +%s)"
        [ -z "$name" ] || record="$record,\"tool_name\":\"$name\""
        [ -z "$notification" ] || record="$record,\"notification_type\":\"$notification\""
        case ${interrupt%x} in true*) record="$record,\"is_interrupt\":true" ;; esac
        record="$record}"

        [ ! -L "$dir" ] || exit 0
        mkdir -p "$dir" 2>/dev/null
        [ -d "$dir" ] || exit 0
        chmod 700 "$dir" 2>/dev/null
        temporary="$dir/.tmp.$$"
        if printf '%s\n' "$record" > "$temporary" 2>/dev/null; then
            mv -f "$temporary" "$dir/$tool-$session.json" 2>/dev/null || rm -f "$temporary"
        fi
        exit 0

        """#.replacingOccurrences(of: "__EVENTS_DIRECTORY__", with: eventsDirectory)
    }
}
