import Foundation
import SwiftUI

enum AIApp: String, CaseIterable, Codable, Identifiable {
    case chatGPT = "chatgpt"
    case claude = "claude"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .chatGPT: return "ChatGPT"
        case .claude: return "Claude"
        }
    }

    private var bundleIdentifiers: [String] {
        switch self {
        // ChatGPT desktop now ships as com.openai.codex; .chat is the old one.
        case .chatGPT: return ["com.openai.codex", "com.openai.chat"]
        case .claude: return ["com.anthropic.claudefordesktop"]
        }
    }

    /// Exact matches only: other OpenAI apps (e.g. Atlas) are not ChatGPT.
    func matches(localizedName: String?, bundleIdentifier: String?) -> Bool {
        if let bundle = bundleIdentifier?.lowercased(), bundleIdentifiers.contains(bundle) {
            return true
        }
        return localizedName == displayName
    }
}

enum ActivityState: String, Codable, CaseIterable {
    case notRunning = "not_running"
    case idle
    case generating
    case needsAttention = "needs_attention"
    case completed
    case error
    case inaccessible

    var title: String {
        switch self {
        case .notRunning: return "未開啟"
        case .idle: return "待命"
        case .generating: return "生成中"
        case .needsAttention: return "等待操作"
        case .completed: return "已完成"
        case .error: return "發生錯誤"
        case .inaccessible: return "無法讀取"
        }
    }

    var color: Color {
        switch self {
        case .notRunning: return Color(white: 0.24)
        case .idle: return .white
        case .generating: return .blue
        case .needsAttention: return .orange
        case .completed: return .green
        case .error: return .red
        case .inaccessible: return .purple
        }
    }

    var symbolName: String {
        switch self {
        case .notRunning: return "circle"
        case .idle: return "circle.fill"
        case .generating: return "waveform.circle.fill"
        case .needsAttention: return "exclamationmark.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        case .inaccessible: return "questionmark.circle.fill"
        }
    }

    var priority: Int {
        switch self {
        case .error: return 70
        case .needsAttention: return 60
        case .generating: return 50
        case .completed: return 40
        case .inaccessible: return 30
        case .idle: return 20
        case .notRunning: return 10
        }
    }
}

struct AppReading: Codable, Identifiable, Equatable {
    let app: AIApp
    var state: ActivityState
    var processIdentifier: Int32?
    var observedAt: Date

    var id: AIApp { app }
}

struct StatusPayload: Codable {
    let aggregate: ActivityState
    let apps: [AppReading]
    let observedAt: Date
}

struct UIProbe: Equatable, Codable {
    let role: String
    let text: String
    let enabled: Bool?
}

struct AccessibilitySnapshot {
    let appIsRunning: Bool
    let isAccessible: Bool
    let processIdentifier: Int32?
    let probes: [UIProbe]
}

struct UsageWindow: Codable, Equatable {
    let percentUsed: Int
    let resetsAt: Date
}

/// Where a usage number came from, shown next to it in the UI.
enum UsageSource: String, Codable {
    case statusline, claudeCLI, codexAppServer, whamAPI, unknown
}

struct ChatGPTUsage: Codable, Equatable {
    let fiveHour: UsageWindow
    let weekly: UsageWindow
    let fetchedAt: Date
    var source: UsageSource = .unknown
}

struct ClaudeUsage: Codable, Equatable {
    let fiveHour: UsageWindow
    let weekly: UsageWindow
    let fetchedAt: Date
    var source: UsageSource = .unknown
}

/// The release build and the TEST build can be installed side by side, so every
/// fixed location they write to differs. An unbundled run counts as release.
struct AppVariant: Equatable {
    let name: String
    let statusFilePath: String

    static let release = AppVariant(name: "AI Status Light", statusFilePath: "/tmp/ai-status-light.json")
    static let test = AppVariant(
        name: "TEST AI Status Light", statusFilePath: "/tmp/ai-status-light-test.json"
    )

    static func named(_ bundleName: String?) -> AppVariant {
        bundleName == test.name ? test : release
    }

    static let current = named(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
}
