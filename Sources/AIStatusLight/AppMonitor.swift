import Combine
import Foundation

@MainActor
final class AppMonitor: ObservableObject {
    @Published private(set) var readings: [AppReading]
    @Published private(set) var aggregateState: ActivityState = .notRunning
    @Published private(set) var accessibilityGranted = false
    @Published var accessibilityScanEnabled: Bool {
        didSet {
            AccessibilitySettings(defaults: .standard).isEnabled = accessibilityScanEnabled
            gate.enabled = accessibilityScanEnabled
            // Losing or gaining a signal source is not a finished turn.
            coreStates = [:]
            completedUntil = [:]
            refresh()
        }
    }
    @Published var webhookURL: String {
        didSet {
            UserDefaults.standard.set(webhookURL, forKey: Self.webhookKey)
        }
    }
    @Published var tc002Enabled: Bool {
        didSet { UserDefaults.standard.set(tc002Enabled, forKey: Self.tc002EnabledKey) }
    }
    @Published var tc002BaseURL: String {
        didSet { UserDefaults.standard.set(tc002BaseURL, forKey: Self.tc002BaseURLKey) }
    }
    @Published var tc002AppName: String {
        didSet { UserDefaults.standard.set(tc002AppName, forKey: Self.tc002AppNameKey) }
    }
    @Published var tc002AutoSwitch: Bool {
        didSet { UserDefaults.standard.set(tc002AutoSwitch, forKey: Self.tc002AutoSwitchKey) }
    }
    @Published var tc002AnimationStyle: TC002AnimationStyle {
        didSet {
            guard tc002AnimationStyle != oldValue else { return }
            TC002AnimationSettings(defaults: .standard).style = tc002AnimationStyle
            // Redraw right away, without pulling the clock to this app.
            publishToTC002(readings: readings, switchAfterUpdate: false)
        }
    }
    @Published var diagnosticsEnabled: Bool {
        didSet { diagnosticsWriter.setEnabled(diagnosticsEnabled) }
    }
    @Published private(set) var tc002StatusMessage = "尚未連線"
    @Published private(set) var tc002Connected = false
    @Published private(set) var tc002IsBusy = false
    @Published private(set) var chatGPTUsage: ChatGPTUsage?
    @Published private(set) var claudeUsage: ClaudeUsage?
    @Published private(set) var chatGPTUsageError: String?
    @Published private(set) var claudeUsageError: String?
    @Published private(set) var claudeBridgeInstalled = false
    @Published private(set) var claudeBridgeError: String?

    private static let webhookKey = "statusWebhookURL"
    private static let tc002EnabledKey = "tc002Enabled"
    private static let tc002BaseURLKey = "tc002BaseURL"
    private static let tc002AppNameKey = "tc002AppName"
    private static let tc002AutoSwitchKey = "tc002AutoSwitch"
    private var gate = AccessibilityGate(
        backend: AccessibilityScanner(),
        runningPID: RunningApps.processIdentifier(for:)
    )
    private let hookEventStore = HookEventStore(
        directory: HookInstaller(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            supportDirectory: HookInstaller.defaultSupportDirectory
        ).eventsDirectory
    )
    private let codexRolloutReader = CodexRolloutReader(
        sessionsDirectory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
    )
    private let output = StatusOutput()
    private let diagnosticsWriter = DiagnosticsWriter(
        settings: DiagnosticsSettings(defaults: .standard),
        rootURL: DiagnosticsWriter.defaultRootURL,
        legacyFileURL: DiagnosticsWriter.defaultLegacyFileURL
    )
    private let tc002Client = TC002Client()
    private let claudeBridge = ClaudeStatuslineBridge(
        settingsURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json"),
        supportDirectory: AppMonitor.supportDirectory
    )
    private var claudeAccumulator = ClaudeUsageAccumulator()
    private var lastClaudeCLIAttempt: Date?
    private var claudeCLIRunning = false
    private var claudeCLIFailedAt: Date?
    private var timer: Timer?
    private var usageTimer: Timer?
    private var claudeUsageTimer: Timer?
    private var tc002Task: Task<Void, Never>?
    private var usageTask: Task<Void, Never>?
    private var claudeUsageTask: Task<Void, Never>?

    private static var supportDirectory: URL {
        DiagnosticsWriter.defaultRootURL
            .appendingPathComponent(DiagnosticsWriter.directoryName, isDirectory: true)
    }
    private var coreStates: [AIApp: ActivityState] = [:]
    private var completedUntil: [AIApp: Date] = [:]
    private var lastPayloadSignature = ""
    private var lastTC002Signature = ""

    init() {
        let now = Date()
        readings = AIApp.allCases.map {
            AppReading(app: $0, state: .notRunning, processIdentifier: nil, observedAt: now)
        }
        webhookURL = UserDefaults.standard.string(forKey: Self.webhookKey) ?? ""
        tc002Enabled = UserDefaults.standard.object(forKey: Self.tc002EnabledKey) as? Bool ?? true
        tc002BaseURL = UserDefaults.standard.string(forKey: Self.tc002BaseURLKey)
            ?? "http://192.168.50.181"
        tc002AppName = UserDefaults.standard.string(forKey: Self.tc002AppNameKey) ?? "ai_status"
        tc002AutoSwitch = UserDefaults.standard.object(forKey: Self.tc002AutoSwitchKey) as? Bool
            ?? true
        tc002AnimationStyle = TC002AnimationSettings(defaults: .standard).style
        diagnosticsEnabled = DiagnosticsSettings(defaults: .standard).isEnabled
        accessibilityScanEnabled = AccessibilitySettings(defaults: .standard).isEnabled
        gate.enabled = accessibilityScanEnabled
        accessibilityGranted = gate.isTrusted
        diagnosticsWriter.removeStaleFiles()
        hookEventStore.prune(olderThan: now.addingTimeInterval(-24 * 60 * 60))

        timer = Timer.scheduledTimer(
            timeInterval: 1.25,
            target: self,
            selector: #selector(timerFired),
            userInfo: nil,
            repeats: true
        )
        timer?.tolerance = 0.2
        refresh()

        usageTimer = Timer.scheduledTimer(
            timeInterval: 120,
            target: self,
            selector: #selector(usageTimerFired),
            userInfo: nil,
            repeats: true
        )
        usageTimer?.tolerance = 10
        refreshChatGPTUsage()

        // Each tick only reads the statusline bridge file; ClaudeUsagePolicy
        // decides when the slower `claude -p /usage` is needed.
        claudeUsageTimer = Timer.scheduledTimer(
            timeInterval: 60,
            target: self,
            selector: #selector(claudeUsageTimerFired),
            userInfo: nil,
            repeats: true
        )
        claudeUsageTimer?.tolerance = 10
        refreshClaudeUsage()
    }

    deinit {
        timer?.invalidate()
        usageTimer?.invalidate()
        claudeUsageTimer?.invalidate()
        tc002Task?.cancel()
        usageTask?.cancel()
        claudeUsageTask?.cancel()
    }

    func refreshChatGPTUsage() {
        usageTask?.cancel()
        usageTask = Task { [weak self] in
            // Looked up each time, so installing the CLI later needs no restart.
            let executable = await Task.detached {
                ToolLocator.locate("codex", extraCandidates: [
                    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
                ])
            }.value
            let fetcher = ChatGPTUsageFetcher(
                appServer: CodexAppServerClient(executableURL: executable, timeout: 20)
            )
            do {
                let usage = try await fetcher.fetchUsage()
                guard !Task.isCancelled, let self else { return }
                self.chatGPTUsage = usage
                self.chatGPTUsageError = nil
                self.publishToTC002(readings: self.readings, switchAfterUpdate: false)
            } catch {
                guard !Task.isCancelled else { return }
                self?.chatGPTUsageError = error.localizedDescription
            }
        }
    }

    @objc private func usageTimerFired() {
        refreshChatGPTUsage()
    }

    func refreshClaudeUsage(manual: Bool = false) {
        claudeBridgeInstalled = claudeBridge.isInstalled()
        if let data = try? Data(contentsOf: claudeBridge.dataURL),
           let reading = ClaudeStatuslineParser.parse(data) {
            applyClaudeReading(reading)
        }

        let now = Date()
        let statuslineCapturedAt = claudeUsage?.source == .statusline ? claudeUsage?.fetchedAt : nil
        guard !claudeCLIRunning, ClaudeUsagePolicy.shouldRunCLI(
            statuslineCapturedAt: statuslineCapturedAt,
            lastCLIAttempt: lastClaudeCLIAttempt,
            now: now,
            manual: manual
        ) else { return }

        lastClaudeCLIAttempt = now
        claudeCLIRunning = true
        let workingDirectory = Self.supportDirectory.appendingPathComponent("usage-probe")
        claudeUsageTask = Task { [weak self] in
            let executable = await Task.detached { ToolLocator.locate("claude") }.value
            let fetcher = ClaudeUsageFetcher(
                executableURL: executable, workingDirectory: workingDirectory, timeout: 60
            )
            do {
                let reading = try await fetcher.fetchUsage()
                self?.claudeUsageError = nil
                self?.applyClaudeReading(reading)
            } catch {
                self?.claudeUsageError = error.localizedDescription
                self?.claudeCLIFailedAt = Date()
            }
            self?.claudeCLIRunning = false
        }
    }

    private func applyClaudeReading(_ reading: ClaudeUsageReading) {
        claudeAccumulator.apply(reading)
        // Newer statusline data makes an earlier CLI error obsolete.
        if let failedAt = claudeCLIFailedAt, reading.capturedAt > failedAt {
            claudeUsageError = nil
            claudeCLIFailedAt = nil
        }
        guard let usage = claudeAccumulator.usage, usage != claudeUsage else { return }
        let numbersChanged = usage.fiveHour != claudeUsage?.fiveHour
            || usage.weekly != claudeUsage?.weekly
        claudeUsage = usage
        if numbersChanged {
            publishToTC002(readings: readings, switchAfterUpdate: false)
        }
    }

    func installClaudeBridge() {
        changeClaudeBridge { try claudeBridge.install() }
    }

    func removeClaudeBridge() {
        var restored = true
        changeClaudeBridge { restored = try claudeBridge.uninstall() }
        if !restored {
            claudeBridgeError = "橋接已移除，但找不到備份，原本的 statusline 指令無法還原"
        }
    }

    private func changeClaudeBridge(_ change: () throws -> Void) {
        do {
            try change()
            claudeBridgeError = nil
        } catch {
            claudeBridgeError = error.localizedDescription
        }
        claudeBridgeInstalled = claudeBridge.isInstalled()
    }

    @objc private func claudeUsageTimerFired() {
        refreshClaudeUsage()
    }

    func requestAccessibilityPermission() {
        gate.requestTrustPrompt()
        refresh()
    }

    func refresh() {
        accessibilityGranted = gate.isTrusted
        let now = Date()

        var nextReadings: [AppReading] = []
        var diagnostics: [DiagnosticAppReport] = []
        var completedThisRefresh = false
        let opinions = SessionStateResolver.opinions(
            hooks: hookEventStore.signals(),
            rollout: codexRolloutReader.signals(now: now),
            now: now
        )

        for app in AIApp.allCases {
            let snapshot = gate.snapshot(for: app)
            // hooks > rollout > Accessibility.
            let opinion = opinions[app] ?? SourceOpinion.none
            let (newCoreState, suppressCompletion) = SessionStateResolver.combine(
                opinion,
                accessibility: StateClassifier.classify(snapshot)
            )
            let previousCoreState = coreStates[app]

            if !suppressCompletion, ActivityTransition.shouldShowCompletion(
                from: previousCoreState,
                to: newCoreState
            ) {
                completedUntil[app] = now.addingTimeInterval(6)
                completedThisRefresh = true
            }

            coreStates[app] = newCoreState
            let displayedState: ActivityState
            if newCoreState == .idle,
               let deadline = completedUntil[app],
               deadline > now {
                displayedState = .completed
            } else {
                displayedState = newCoreState
            }

            nextReadings.append(AppReading(
                app: app,
                state: displayedState,
                processIdentifier: snapshot.processIdentifier,
                observedAt: now
            ))

            if diagnosticsEnabled {
                var localSignals: [DiagnosticLocalSignal] = []
                if case .active(let state) = opinion {
                    switch (app, state) {
                    case (.chatGPT, .generating): localSignals.append(.chatGPTTurnInProgress)
                    case (.claude, .needsAttention): localSignals.append(.claudeWaitingForInput)
                    case (.claude, .generating): localSignals.append(.claudeTurnInProgress)
                    default: break
                    }
                }
                diagnostics.append(DiagnosticsBuilder.makeAppReport(
                    app: app,
                    state: displayedState,
                    probes: snapshot.probes,
                    localSignals: localSignals
                ))
            }
        }

        if completedThisRefresh {
            CompletionSound.play()
        }

        readings = nextReadings
        diagnosticsWriter.publishDiagnostics(DiagnosticReport(apps: diagnostics, observedAt: now))

        aggregateState = readings
            .map(\.state)
            .max(by: { $0.priority < $1.priority }) ?? .notRunning

        let payload = StatusPayload(
            aggregate: aggregateState,
            apps: readings,
            observedAt: now
        )
        let signature = readings
            .map { "\($0.app.rawValue):\($0.state.rawValue)" }
            .joined(separator: "|")
        let webhookSignature = signature + "|\(webhookURL)"

        if webhookSignature != lastPayloadSignature {
            lastPayloadSignature = webhookSignature
            output.publish(payload, webhookURL: webhookURL)
        }

        let tc002Signature = [
            signature,
            tc002BaseURL,
            tc002AppName,
            String(tc002AutoSwitch),
            String(tc002Enabled)
        ].joined(separator: "|")
        if tc002Enabled, tc002Signature != lastTC002Signature {
            lastTC002Signature = tc002Signature
            publishToTC002(readings: readings, switchAfterUpdate: tc002AutoSwitch)
        }
    }

    func sendTestSignal() {
        let now = Date()
        let payload = StatusPayload(
            aggregate: .needsAttention,
            apps: readings,
            observedAt: now
        )
        output.publish(payload, webhookURL: webhookURL)
    }

    func testTC002Connection() {
        let baseURL = tc002BaseURL
        runTC002Operation(initialMessage: "正在連線…") { [tc002Client] in
            let info = try await tc002Client.deviceInfo(baseAddress: baseURL)
            return "已連線 TC002 · App \(info.appVer) · MCU \(info.mcuVer)"
        }
    }

    func syncTC002Now() {
        lastTC002Signature = ""
        publishToTC002(readings: readings, switchAfterUpdate: tc002AutoSwitch)
    }

    func sendTC002TestPattern() {
        let now = Date()
        let testReadings = [
            AppReading(
                app: .chatGPT,
                state: .generating,
                processIdentifier: nil,
                observedAt: now
            ),
            AppReading(
                app: .claude,
                state: .needsAttention,
                processIdentifier: nil,
                observedAt: now
            )
        ]
        publishToTC002(readings: testReadings, switchAfterUpdate: true)
    }

    func sendTC002Preview(chatGPT: ActivityState, claude: ActivityState) {
        let now = Date()
        let previewReadings = [
            AppReading(app: .chatGPT, state: chatGPT, processIdentifier: nil, observedAt: now),
            AppReading(app: .claude, state: claude, processIdentifier: nil, observedAt: now)
        ]
        publishToTC002(readings: previewReadings, switchAfterUpdate: true)
    }

    func switchToTC002App() {
        let baseURL = tc002BaseURL
        let appName = tc002AppName
        runTC002Operation(initialMessage: "正在切換畫面…") { [tc002Client] in
            try await tc002Client.switchToCustomApp(
                baseAddress: baseURL,
                appName: appName
            )
            return "已切換到 \(appName)"
        }
    }

    private func publishToTC002(readings: [AppReading], switchAfterUpdate: Bool) {
        guard tc002Enabled else { return }
        let baseURL = tc002BaseURL
        let appName = tc002AppName

        let usage = chatGPTUsage
        let claudeUsageSnapshot = claudeUsage
        let style = tc002AnimationStyle
        runTC002Operation(initialMessage: "正在同步狀態…") { [tc002Client] in
            let payload = try TC002PayloadBuilder.makePayload(
                readings: readings,
                chatGPTUsage: usage,
                claudeUsage: claudeUsageSnapshot,
                style: style
            )
            try await tc002Client.updateCustomApp(
                baseAddress: baseURL,
                appName: appName,
                payload: payload
            )
            if switchAfterUpdate {
                try await tc002Client.switchToCustomApp(
                    baseAddress: baseURL,
                    appName: appName
                )
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            return "已同步 · \(formatter.string(from: Date()))"
        }
    }

    private func runTC002Operation(
        initialMessage: String,
        operation: @escaping () async throws -> String
    ) {
        tc002Task?.cancel()
        tc002IsBusy = true
        tc002StatusMessage = initialMessage

        tc002Task = Task { [weak self] in
            do {
                let message = try await operation()
                guard !Task.isCancelled else { return }
                self?.tc002Connected = true
                self?.tc002StatusMessage = message
                self?.tc002IsBusy = false
            } catch {
                guard !Task.isCancelled else { return }
                self?.tc002Connected = false
                self?.tc002StatusMessage = error.localizedDescription
                self?.tc002IsBusy = false
            }
        }
    }

    @objc private func timerFired() {
        refresh()
    }
}
