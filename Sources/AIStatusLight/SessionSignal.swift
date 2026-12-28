import Foundation

/// A coding agent that reports its sessions through hooks or rollout files.
enum AgentTool: String, CaseIterable {
    case claude
    case codex

    var app: AIApp {
        switch self {
        case .claude: return .claude
        case .codex: return .chatGPT
        }
    }
}

enum SessionPhase: Equatable {
    case working
    case waiting
    case finished
    case interrupted
    case failed
}

/// The latest known state of one agent session. Carries no conversation content.
struct SessionSignal: Equatable {
    let tool: AgentTool
    let session: String
    let phase: SessionPhase
    /// When the event that set the phase happened.
    let eventDate: Date
    /// Last sign of life; timeouts are measured from here.
    let lastActivity: Date
    let toolPending: Bool
}
