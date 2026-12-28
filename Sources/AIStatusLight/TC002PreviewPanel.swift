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
                    Text("待命時保留品牌角色：GPT 綠色結、Claw 橘色小吉祥物。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("52 × 16")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            TC002PixelDisplay(chatGPT: chatGPTState, claude: claudeState)
                .frame(maxWidth: .infinity)

            HStack(spacing: 12) {
                Picker("GPT", selection: $chatGPTState) {
                    ForEach(previewStates, id: \.rawValue) { state in
                        Text(state.title).tag(state)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Picker("Claw", selection: $claudeState) {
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

    private var previewStates: [ActivityState] {
        [.notRunning, .idle, .generating, .needsAttention, .completed, .error, .inaccessible]
    }
}

private struct TC002PixelDisplay: View {
    let chatGPT: ActivityState
    let claude: ActivityState

    private let scale: CGFloat = 5
    private let frameInterval: TimeInterval = 0.34
    private let animatedStates: Set<ActivityState> = [.idle, .generating, .needsAttention, .completed, .error]

    var body: some View {
        TimelineView(.periodic(from: .now, by: frameInterval)) { timeline in
            let mascotFrame = animatedStates.contains(claude)
                ? Int(timeline.date.timeIntervalSinceReferenceDate / frameInterval) % 3
                : 0

            ZStack(alignment: .topLeading) {
                ForEach(TC002Artwork.rectangles(chatGPT: chatGPT, claude: claude, mascotFrame: mascotFrame)) { rect in
                    Rectangle()
                        .fill(Color(tc002Hex: rect.color))
                        .frame(width: CGFloat(rect.width) * scale, height: CGFloat(rect.height) * scale)
                        .offset(x: CGFloat(rect.x) * scale, y: CGFloat(rect.y) * scale)
                }

                previewLabel("GPT", x: 5)
                previewLabel("CLAW", x: 31)
            }
            .frame(
                width: CGFloat(TC002Artwork.canvasWidth) * scale,
                height: CGFloat(TC002Artwork.canvasHeight) * scale,
                alignment: .topLeading
            )
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(.white.opacity(0.05)))
            .accessibilityLabel("TC002 像素預覽：GPT \(chatGPT.title)，Claw \(claude.title)")
        }
    }

    private func previewLabel(_ text: String, x: Int) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .black, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 15 * scale, height: 5 * scale, alignment: .center)
            .offset(x: CGFloat(x) * scale, y: -1)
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
