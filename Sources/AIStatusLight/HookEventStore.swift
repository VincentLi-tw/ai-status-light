import Foundation

/// Reads the per-session event files written by hook.sh.
struct HookEventStore {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    private struct Record: Decodable {
        let event: String
        let time: Double
        let tool_name: String?
        let notification_type: String?
        let is_interrupt: Bool?
    }

    private static let questionTools: Set<String> = [
        "AskUserQuestion", "ExitPlanMode", "request_user_input"
    ]

    func signals() -> [SessionSignal] {
        files().compactMap(signal)
    }

    /// Removes event files (and leftover temporary files) not touched since `date`.
    func prune(olderThan date: Date) {
        for url in files() {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  modified < date else { continue }
            unlink(url.path)
        }
    }

    private func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
    }

    private func signal(_ url: URL) -> SessionSignal? {
        let name = url.lastPathComponent
        guard url.pathExtension == "json",
              let tool = AgentTool.allCases.first(where: { name.hasPrefix($0.rawValue + "-") })
        else { return nil }
        let session = String(name.dropFirst(tool.rawValue.count + 1).dropLast(".json".count))
        guard !session.isEmpty, !session.contains("."),
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              let phase = Self.phase(of: record)
        else { return nil }

        let date = Date(timeIntervalSince1970: record.time)
        return SessionSignal(
            tool: tool,
            session: session,
            phase: phase,
            eventDate: date,
            lastActivity: date,
            toolPending: record.event == "PreToolUse" && phase == .working
        )
    }

    private static func phase(of record: Record) -> SessionPhase? {
        switch record.event {
        case "UserPromptSubmit", "PostToolUse":
            return .working
        case "PreToolUse":
            return questionTools.contains(record.tool_name ?? "") ? .waiting : .working
        case "PostToolUseFailure":
            return record.is_interrupt == true ? .interrupted : .working
        case "PermissionRequest":
            return .waiting
        case "Notification":
            switch record.notification_type {
            case "permission_prompt", "elicitation_dialog", "elicitation_url_dialog",
                 "agent_needs_input":
                return .waiting
            case "idle_prompt":
                return .interrupted
            case "elicitation_complete", "elicitation_response":
                return .working
            default:
                return nil
            }
        case "Stop": return .finished
        case "StopFailure": return .failed
        case "Interrupt", "SessionEnd": return .interrupted
        default: return nil
        }
    }
}
