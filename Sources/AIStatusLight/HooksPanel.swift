import SwiftUI

/// Install and remove the status hooks. Nothing is changed until a button is pressed.
struct HooksPanel: View {
    @State private var installed: Set<AgentTool> = []
    @State private var message = ""

    private let installer = HookInstaller(
        homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
        supportDirectory: HookInstaller.defaultSupportDirectory
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("狀態 hooks")
                .font(.headline)
            Text("安裝後由 Claude Code 與 Codex 直接回報狀態，比畫面掃描可靠。只記錄事件名稱與工具名稱，不記錄對話內容；不會覆蓋你原有的 hooks。")
                .font(.caption)
                .foregroundStyle(.secondary)

            row(.claude, title: "Claude Code", path: "~/.claude/settings.json")
            row(.codex, title: "Codex", path: "~/.codex/hooks.json")

            Text("Codex 安裝後需在 Codex 裡用 /hooks 檢視並信任，hooks 才會執行。未安裝時，Codex 仍可由本機 session 記錄判斷工作中與完成。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .background(.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .onAppear { reload() }
    }

    private func row(_ tool: AgentTool, title: String, path: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(title)：\(installed.contains(tool) ? "已安裝" : "未安裝")")
                Text(path)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Button(installed.contains(tool) ? "重新安裝" : "安裝") {
                perform("已安裝 \(title) hooks") { try installer.install(tool) }
            }
            Button("移除") {
                perform("已移除 \(title) hooks") { try installer.uninstall(tool) }
            }
        }
    }

    private func perform(_ success: String, _ action: () throws -> Void) {
        do {
            try action()
            message = success
        } catch {
            message = error.localizedDescription
        }
        reload()
    }

    private func reload() {
        installed = Set(AgentTool.allCases.filter(installer.isInstalled))
    }
}

/// Shown inside the Claude usage panel, but defined here so that everything
/// which edits Claude Code's settings is triggered from this one file.
struct ClaudeStatuslineBridgeControls: View {
    @EnvironmentObject private var monitor: AppMonitor

    var body: some View {
        Divider()
        HStack {
            Text(monitor.claudeBridgeInstalled
                ? "statusline 橋接已安裝，Claude Code 回應時即時更新用量。"
                : "安裝 statusline 橋接可即時更新用量。會修改 ~/.claude/settings.json，原有的 statusline 照常顯示，可隨時移除。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if monitor.claudeBridgeInstalled {
                Button("移除橋接") { monitor.removeClaudeBridge() }
            } else {
                Button("安裝橋接") { monitor.installClaudeBridge() }
            }
        }
        if let message = monitor.claudeBridgeError {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}
