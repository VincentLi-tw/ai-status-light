import SwiftUI

@main
struct AIStatusLightApp: App {
    @StateObject private var monitor = AppMonitor()

    var body: some Scene {
        WindowGroup("AI Status Light") {
            DashboardView()
                .environmentObject(monitor)
        }
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            ForEach(monitor.readings) { reading in
                Label(
                    "\(reading.app.displayName)：\(reading.state.title)",
                    systemImage: reading.state.symbolName
                )
            }
            Divider()
            Button("立即重新偵測") {
                monitor.refresh()
            }
            Button("結束 AI Status Light") {
                NSApplication.shared.terminate(nil)
            }
        } label: {
            Image(systemName: monitor.aggregateState.symbolName)
                .accessibilityLabel("AI Status Light：\(monitor.aggregateState.title)")
        }
    }
}
