import SwiftUI

struct DashboardView: View {
    @EnvironmentObject private var monitor: AppMonitor

    private static var versionLabel: String {
        let info = Bundle.main.infoDictionary
        guard let shortVersion = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String else {
            return "開發版本（未封裝）"
        }
        return "v\(shortVersion) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                HStack(spacing: 16) {
                    ForEach(monitor.readings) { reading in
                        StatusCard(reading: reading)
                    }
                }

                accessibilityPanel
                permissionPanel
                HooksPanel()
                chatGPTUsagePanel
                claudeUsagePanel
                tc002Panel
                TC002PreviewPanel()
                webhookPanel
                diagnosticsPanel

                Text("本機狀態同時寫入 /tmp/ai-status-light.json")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(Self.versionLabel)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(24)
        }
        .frame(minWidth: 680, minHeight: 650)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tc002Panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ulanzi TC002")
                    .font(.headline)
                Spacer()
                Toggle("啟用", isOn: $monitor.tc002Enabled)
                    .toggleStyle(.switch)
            }

            HStack {
                TextField("例如：http://192.168.50.181", text: $monitor.tc002BaseURL)
                    .textFieldStyle(.roundedBorder)
                Button("測試連線") {
                    monitor.testTC002Connection()
                }
                .disabled(!tc002Ready || monitor.tc002IsBusy)
            }

            HStack {
                Text("Custom App")
                    .foregroundStyle(.secondary)
                TextField("ai_status", text: $monitor.tc002AppName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Spacer()
                Toggle("狀態改變時自動切換", isOn: $monitor.tc002AutoSwitch)
                    .toggleStyle(.switch)
            }

            HStack(spacing: 10) {
                Circle()
                    .fill(monitor.tc002Connected ? Color.green : Color.secondary)
                    .frame(width: 8, height: 8)
                Text(monitor.tc002StatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if monitor.tc002IsBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button("同步現在狀態") {
                    monitor.syncTC002Now()
                }
                Button("顯示測試動畫") {
                    monitor.sendTC002TestPattern()
                }
                Button("切到狀態畫面") {
                    monitor.switchToTC002App()
                }
            }
            .disabled(!tc002Ready || monitor.tc002IsBusy)

            Text("狀態改變時只傳送一次；GIF 動畫會由時鐘本機循環播放。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .opacity(monitor.tc002Enabled ? 1 : 0.55)
    }

    @ViewBuilder
    private var chatGPTUsagePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ChatGPT 用量")
                .font(.headline)

            if let usage = monitor.chatGPTUsage {
                UsageBarRow(title: "5 小時額度", window: usage.fiveHour)
                UsageBarRow(title: "週額度", window: usage.weekly)
                Text("更新於 \(usage.fetchedAt.formatted(date: .omitted, time: .standard))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("尚未取得用量，需要 ChatGPT 桌面版登入過（讀取 ~/.codex/auth.json）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var claudeUsagePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Claude 用量")
                .font(.headline)

            if let usage = monitor.claudeUsage {
                UsageBarRow(title: "5 小時額度", window: usage.fiveHour)
                UsageBarRow(title: "週額度", window: usage.weekly)
                Text("更新於 \(usage.fetchedAt.formatted(date: .omitted, time: .standard)) · 每 10 分鐘檢查一次（每次會花一點點額度）")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("尚未取得用量，需要 Claude Code 登入過（讀取 macOS 鑰匙圈裡的 Claude Code-credentials）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var tc002Ready: Bool {
        monitor.tc002Enabled
            && !monitor.tc002BaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !monitor.tc002AppName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI Status Light")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text("ChatGPT 與 Claude 的桌面狀態提示燈")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Label(monitor.aggregateState.title, systemImage: monitor.aggregateState.symbolName)
                .font(.headline)
                .foregroundStyle(monitor.aggregateState.color)
        }
    }

    @ViewBuilder
    private var permissionPanel: some View {
        if monitor.accessibilityScanEnabled && !monitor.accessibilityGranted {
            HStack(spacing: 12) {
                Image(systemName: "hand.raised.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要「輔助使用」權限")
                        .font(.headline)
                    Text("只讀取輸入框附近控制項的名稱與狀態，不儲存對話內容。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("開啟權限設定") {
                    monitor.requestAccessibilityPermission()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
            .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var accessibilityPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("使用輔助使用掃描", isOn: $monitor.accessibilityScanEnabled)
                .toggleStyle(.switch)
            Text("預設關閉。開啟後可從桌面版聊天視窗輸入框附近的按鈕判斷生成中與等待操作，需要 macOS「輔助使用」權限；hooks 與 Codex session 記錄的狀態優先；關閉時只顯示是否開啟與這兩者回報的狀態。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var diagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("診斷輸出（除錯用）", isOn: $monitor.diagnosticsEnabled)
                .toggleStyle(.switch)
            Text("預設關閉。開啟後只記錄狀態與關鍵字命中，不寫入按鈕文字或對話標題；關閉時會刪除檔案。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("~/Library/Application Support/AI Status Light/diagnostics.json")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
        .padding(14)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var webhookPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ESP32 Webhook（選填）")
                .font(.headline)
            HStack {
                TextField("例如：http://192.168.1.50/state", text: $monitor.webhookURL)
                    .textFieldStyle(.roundedBorder)
                Button("測試黃燈") {
                    monitor.sendTestSignal()
                }
                .disabled(monitor.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("狀態改變時會 POST JSON；留空即可只使用螢幕燈號。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct StatusCard: View {
    let reading: AppReading
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                if reading.state == .generating {
                    Circle()
                        .fill(reading.state.color.opacity(0.22))
                        .frame(width: pulse ? 112 : 82, height: pulse ? 112 : 82)
                        .animation(
                            .easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                            value: pulse
                        )
                }
                Circle()
                    .fill(reading.state.color)
                    .frame(width: 72, height: 72)
                    .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 1))
                    .shadow(color: reading.state.color.opacity(0.45), radius: 14)
            }
            .frame(height: 112)

            Text(reading.app.displayName)
                .font(.title3.bold())
            Text(reading.state.title)
                .foregroundStyle(.secondary)
            if let pid = reading.processIdentifier {
                Text("PID \(pid)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .onAppear { pulse = true }
    }
}

private struct UsageBarRow: View {
    let title: String
    let window: UsageWindow

    private var barColor: Color {
        switch window.percentUsed {
        case ..<70: return .green
        case 70..<90: return .orange
        default: return .red
        }
    }

    private static func chineseRelativeReset(_ date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSinceNow.rounded()))
        if seconds < 3600 {
            return "\(max(1, seconds / 60)) 分鐘"
        }
        if seconds < 86_400 {
            return "\(seconds / 3600) 小時"
        }
        return "\(seconds / 86_400) 天"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text("已使用 \(window.percentUsed)% · \(Self.chineseRelativeReset(window.resetsAt))後重置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.secondary.opacity(0.2))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(barColor)
                        .frame(width: geometry.size.width * CGFloat(min(100, max(0, window.percentUsed))) / 100)
                }
            }
            .frame(height: 6)
        }
    }
}
