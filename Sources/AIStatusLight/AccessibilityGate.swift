import Foundation

protocol AccessibilityBackend {
    var isTrusted: Bool { get }
    func requestTrustPrompt()
    func snapshot(for target: AIApp, processIdentifier: Int32) -> AccessibilitySnapshot
}

/// The only route to the Accessibility backend. While disabled, the backend is
/// never called; whether an app is running comes from `runningPID` alone.
struct AccessibilityGate {
    private let backend: AccessibilityBackend
    private let runningPID: (AIApp) -> Int32?
    var enabled = false

    init(backend: AccessibilityBackend, runningPID: @escaping (AIApp) -> Int32?) {
        self.backend = backend
        self.runningPID = runningPID
    }

    var isTrusted: Bool {
        enabled && backend.isTrusted
    }

    func requestTrustPrompt() {
        guard enabled else { return }
        backend.requestTrustPrompt()
    }

    func snapshot(for target: AIApp) -> AccessibilitySnapshot {
        let pid = runningPID(target)
        if enabled, let pid {
            return backend.snapshot(for: target, processIdentifier: pid)
        }
        // Scanning being off is not a read failure, so the app stays
        // "accessible" and local signals (or idle) decide its state.
        return AccessibilitySnapshot(
            appIsRunning: pid != nil,
            isAccessible: true,
            processIdentifier: pid,
            probes: []
        )
    }
}
