import SwiftUI

@main
struct AIStatusLightApp: App {
    @StateObject private var monitor = AppMonitor()

    var body: some Scene {
        WindowGroup(AppVariant.current.name) {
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
            Button("結束 \(AppVariant.current.name)") {
                NSApplication.shared.terminate(nil)
            }
        } label: {
            Image(systemName: monitor.aggregateState.symbolName)
                .accessibilityLabel("\(AppVariant.current.name)：\(monitor.aggregateState.title)")
        }
    }
}
