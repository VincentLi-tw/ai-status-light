import SwiftUI

struct TC002PreviewPanel: View {
    @EnvironmentObject private var monitor: AppMonitor
    @State private var chatGPTState: ActivityState = .idle
    @State private var claudeState: ActivityState = .idle

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TC002 像素風格預覽")
                        .font(.headline)
                    Text(styleDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("52 × 16")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            TC002PixelDisplay(
                chatGPT: chatGPTState,
                claude: claudeState,
                style: monitor.tc002AnimationStyle,
                chatGPTUsage: monitor.chatGPTUsage,
                claudeUsage: monitor.claudeUsage
            )
                .frame(maxWidth: .infinity)

            HStack(spacing: 12) {
                Picker("GPT", selection: $chatGPTState) {
                    ForEach(previewStates, id: \.rawValue) { state in
                        Text(state.title).tag(state)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Picker(monitor.tc002AnimationStyle == .mascot ? "Claw" : "Claude", selection: $claudeState) {
                    ForEach(previewStates, id: \.rawValue) { state in
                        Text(state.title).tag(state)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Button("套用這個預覽") {
                    monitor.sendTC002Preview(chatGPT: chatGPTState, claude: claudeState)
                }
                .disabled(!monitor.tc002Enabled || monitor.tc002IsBusy)
            }
        }
        .padding(14)
        .background(.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var styleDescription: String {
        switch monitor.tc002AnimationStyle {
        case .normal: return "以狀態色圓點與動畫表示目前狀態。"
        case .mascot: return "待命時保留品牌角色：GPT 綠色結、Claw 橘色小吉祥物。"
        case .meter: return "上下兩列：狀態燈加上 5 小時（粗）與週（細）用量條。"
        case .icon: return "用大符號表示狀態，兩側直條是用量。"
        }
    }

    private var previewStates: [ActivityState] {
        [.notRunning, .idle, .generating, .needsAttention, .completed, .error, .inaccessible]
    }
}

private struct TC002PixelDisplay: View {
    let chatGPT: ActivityState
    let claude: ActivityState
    let style: TC002AnimationStyle
    let chatGPTUsage: ChatGPTUsage?
    let claudeUsage: ClaudeUsage?

    private let scale: CGFloat = 5
    private let animatedStates: Set<ActivityState> = [.idle, .generating, .needsAttention, .completed, .error]

    var body: some View {
        let frameInterval = TC002Artwork.frameInterval(style: style)
        TimelineView(.periodic(from: .now, by: frameInterval)) { timeline in
            let tick = Int(timeline.date.timeIntervalSinceReferenceDate / frameInterval)
            // The mascot poses repeat every three ticks and only follow Claude's
            // state; the other styles loop on their own on both sides.
            let frame = style == .mascot ? (animatedStates.contains(claude) ? tick % 3 : 0) : tick
            let labels = TC002Artwork.labels(style: style)

            ZStack(alignment: .topLeading) {
                let pixels = TC002Artwork.rectangles(
                    chatGPT: chatGPT, claude: claude, style: style, frame: frame,
                    chatGPTUsage: chatGPTUsage, claudeUsage: claudeUsage
                )
                ForEach(pixels) { rect in
                    Rectangle()
                        .fill(Color(tc002Hex: rect.color))
                        .frame(width: CGFloat(rect.width) * scale, height: CGFloat(rect.height) * scale)
                        .offset(x: CGFloat(rect.x) * scale, y: CGFloat(rect.y) * scale)
                }

                ForEach(labels, id: \.content) { label in
                    previewLabel(label.content, x: label.rect[0], y: label.rect[1], width: label.rect[2])
                }
            }
            .frame(
                width: CGFloat(TC002Artwork.canvasWidth) * scale,
                height: CGFloat(TC002Artwork.canvasHeight) * scale,
                alignment: .topLeading
            )
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(.white.opacity(0.05)))
            .accessibilityLabel("TC002 像素預覽：GPT \(chatGPT.title)，\(style == .mascot ? "Claw" : "Claude") \(claude.title)")
        }
    }

    private func previewLabel(_ text: String, x: Int, y: Int, width: Int) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .black, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: CGFloat(width) * scale, height: 5 * scale, alignment: .center)
            .offset(x: CGFloat(x) * scale, y: CGFloat(y) * scale - 1)
    }
}

private extension Color {
    init(tc002Hex: String) {
        let hex = tc002Hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(hex, radix: 16) ?? 0
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
