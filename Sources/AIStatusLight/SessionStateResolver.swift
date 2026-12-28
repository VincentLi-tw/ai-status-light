import Foundation

/// What the hook and rollout sources think about one app.
enum SourceOpinion: Equatable {
    case active(ActivityState)
    case ended(completed: Bool)
    case none
}

/// Merges the sources: hooks > rollout > Accessibility.
enum SessionStateResolver {
    /// How long a finished, interrupted or expired session is still reported.
    static let endedWindow: TimeInterval = 30
    /// A rollout event this much newer than the hook event means the hooks did
    /// not see it (not installed or not trusted), so the rollout wins.
    static let rolloutLead: TimeInterval = 5

    private enum Source { case hooks, rollout }

    private enum Verdict {
        case active(ActivityState)
        case ended(completed: Bool, at: Date)
        case gone
    }

    private struct Key: Hashable {
        let tool: AgentTool
        let session: String
    }

    static func opinions(
        hooks: [SessionSignal],
        rollout: [SessionSignal],
        now: Date
    ) -> [AIApp: SourceOpinion] {
        let hookSessions = Dictionary(grouping: hooks) { Key(tool: $0.tool, session: $0.session) }
        let rolloutSessions = Dictionary(grouping: rollout) { Key(tool: $0.tool, session: $0.session) }
        var verdicts: [AIApp: [Verdict]] = [:]

        for key in Set(hookSessions.keys).union(rolloutSessions.keys) {
            let hook = hookSessions[key]?.max { $0.eventDate < $1.eventDate }
            // Several rollout files can share a session id (subagent threads).
            let files = rolloutSessions[key] ?? []
            let chosen: [Verdict]
            if let hook {
                let rolloutIsNewer = files.contains {
                    $0.eventDate.timeIntervalSince(hook.eventDate) > rolloutLead
                }
                if rolloutIsNewer || (!files.isEmpty && isExpiredActive(hook, now: now)) {
                    chosen = files.map { verdict($0, from: .rollout, now: now) }
                } else {
                    chosen = [verdict(hook, from: .hooks, now: now)]
                }
            } else {
                chosen = files.map { verdict($0, from: .rollout, now: now) }
            }
            verdicts[key.tool.app, default: []].append(contentsOf: chosen)
        }

        return verdicts.compactMapValues(summarize)
    }

    static func combine(
        _ opinion: SourceOpinion,
        accessibility: ActivityState
    ) -> (state: ActivityState, suppressCompletion: Bool) {
        switch opinion {
        case .active(let state):
            return (state, false)
        case .ended(let completed):
            switch accessibility {
            case .generating, .needsAttention, .error:
                return (accessibility, !completed)
            default:
                // Idle even when the desktop app is closed, so that a CLI turn
                // can still be shown as completed.
                return (.idle, !completed)
            }
        case .none:
            return (accessibility, false)
        }
    }

    private static func timeLimit(_ signal: SessionSignal, from source: Source) -> TimeInterval? {
        switch signal.phase {
        case .working:
            if source == .rollout { return 15 * 60 }
            return signal.toolPending ? 60 * 60 : 10 * 60
        case .waiting: return 60 * 60
        case .failed: return 60
        case .finished, .interrupted: return nil
        }
    }

    private static func isExpiredActive(_ signal: SessionSignal, now: Date) -> Bool {
        guard signal.phase == .working || signal.phase == .waiting,
              let limit = timeLimit(signal, from: .hooks) else { return false }
        return now.timeIntervalSince(signal.lastActivity) > limit
    }

    private static func verdict(_ signal: SessionSignal, from source: Source, now: Date) -> Verdict {
        var endedAt = signal.lastActivity
        if let limit = timeLimit(signal, from: source) {
            if now.timeIntervalSince(signal.lastActivity) <= limit {
                switch signal.phase {
                case .waiting: return .active(.needsAttention)
                case .failed: return .active(.error)
                default: return .active(.generating)
                }
            }
            endedAt = signal.lastActivity.addingTimeInterval(limit)
        }
        guard now.timeIntervalSince(endedAt) <= endedWindow else { return .gone }
        return .ended(completed: signal.phase == .finished, at: endedAt)
    }

    private static func summarize(_ verdicts: [Verdict]) -> SourceOpinion? {
        var active: ActivityState?
        var latestEnd: (completed: Bool, at: Date)?
        for verdict in verdicts {
            switch verdict {
            case .active(let state):
                if state.priority > (active?.priority ?? Int.min) { active = state }
            case .ended(let completed, let date):
                if date > (latestEnd?.at ?? .distantPast) { latestEnd = (completed, date) }
            case .gone:
                break
            }
        }
        if let active { return .active(active) }
        if let latestEnd { return .ended(completed: latestEnd.completed) }
        return nil
    }
}
