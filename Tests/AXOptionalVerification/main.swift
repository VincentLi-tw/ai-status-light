// Spec: docs/test-specs/ax-optional.md
//
// No test calls a real Accessibility API, touches UserDefaults.standard or
// writes to the real Home / Application Support. The only files written are an
// isolated UserDefaults plist inside a temporary directory.
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
}

let projectDirectory = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : FileManager.default.currentDirectoryPath
)

// MARK: - AccessibilityGate fixtures

final class SpyBackend: AccessibilityBackend {
    var trusted = true
    var result = AccessibilitySnapshot(
        appIsRunning: true, isAccessible: true, processIdentifier: 42,
        probes: [UIProbe(role: "AXButton", text: "Stop", enabled: true)]
    )
    private(set) var trustReads = 0
    private(set) var prompts = 0
    private(set) var snapshots: [(app: AIApp, pid: Int32)] = []
    var totalCalls: Int { trustReads + prompts + snapshots.count }

    var isTrusted: Bool {
        trustReads += 1
        return trusted
    }
    func requestTrustPrompt() { prompts += 1 }
    func snapshot(for app: AIApp, processIdentifier: Int32) -> AccessibilitySnapshot {
        snapshots.append((app, processIdentifier))
        return result
    }
}

let pids: [AIApp: Int32] = [.chatGPT: 41, .claude: 42]

func makeGate(
    _ backend: SpyBackend, enabled: Bool, running: [AIApp: Int32] = pids
) -> AccessibilityGate {
    var gate = AccessibilityGate(backend: backend, runningPID: { running[$0] })
    gate.enabled = enabled
    return gate
}

// MARK: - AccessibilityGate

func testGateStartsDisabled() throws {
    let backend = SpyBackend()
    let gate = AccessibilityGate(backend: backend, runningPID: { pids[$0] })
    try require(!gate.enabled, "A new gate must be disabled until told otherwise")
    let snapshot = gate.snapshot(for: .claude)
    try require(snapshot.appIsRunning, "Running state must still come from runningPID")
    try require(backend.totalCalls == 0, "A new gate called the backend")
}

func testGateDisabledTrustIsFalseWithoutBackend() throws {
    let backend = SpyBackend()
    var gate = makeGate(backend, enabled: false)
    try require(!gate.isTrusted, "Disabled gate must report not trusted")
    try require(backend.totalCalls == 0, "isTrusted touched the backend while disabled")
    gate.enabled = true
    try require(gate.isTrusted && backend.trustReads == 1, "Enabled gate must ask the backend")
}

func testGateTrustPrompt() throws {
    let backend = SpyBackend()
    var gate = makeGate(backend, enabled: false)
    gate.requestTrustPrompt()
    try require(backend.totalCalls == 0, "Prompted for permission while disabled")
    gate.enabled = true
    gate.requestTrustPrompt()
    try require(backend.prompts == 1, "Enabled gate must prompt exactly once")
}

func testGateDisabledSnapshotWithoutBackend() throws {
    let backend = SpyBackend()
    backend.trusted = false
    let gate = makeGate(backend, enabled: false)
    for app in AIApp.allCases {
        let snapshot = gate.snapshot(for: app)
        try require(snapshot.appIsRunning, "\(app): must be running")
        try require(snapshot.isAccessible, "\(app): off is not the same as unreadable")
        try require(snapshot.processIdentifier == pids[app], "\(app): wrong pid")
        try require(snapshot.probes.isEmpty, "\(app): disabled gate produced probes")
    }
    try require(backend.totalCalls == 0, "snapshot touched the backend while disabled")
}

func testGateEnabledSnapshotForwards() throws {
    let backend = SpyBackend()
    let gate = makeGate(backend, enabled: true)
    let snapshot = gate.snapshot(for: .chatGPT)
    try require(backend.snapshots.count == 1, "Backend snapshot must be called once")
    try require(
        backend.snapshots.first?.app == .chatGPT && backend.snapshots.first?.pid == 41,
        "Wrong app or pid forwarded"
    )
    try require(
        snapshot.probes == backend.result.probes && snapshot.processIdentifier == 42,
        "Backend result must be returned unchanged"
    )
}

func testGateToggleOffStopsCalls() throws {
    let backend = SpyBackend()
    var gate = makeGate(backend, enabled: true)
    _ = gate.snapshot(for: .claude)
    try require(backend.snapshots.count == 1, "Enabled gate must scan")
    let before = backend.totalCalls
    gate.enabled = false
    _ = gate.isTrusted
    gate.requestTrustPrompt()
    try require(gate.snapshot(for: .claude).probes.isEmpty, "Old probes survived turning off")
    try require(backend.totalCalls == before, "Backend called after turning off")
}

func testGateAppNotRunning() throws {
    for enabled in [false, true] {
        let backend = SpyBackend()
        let gate = makeGate(backend, enabled: enabled, running: [.claude: 42])
        let absent = gate.snapshot(for: .chatGPT)
        try require(!absent.appIsRunning, "No pid means not running (enabled: \(enabled))")
        try require(absent.processIdentifier == nil && absent.probes.isEmpty, "Stale data")
        try require(backend.snapshots.isEmpty, "Scanned an app that is not running")
        if !enabled { try require(backend.totalCalls == 0, "Disabled gate called the backend") }
        try require(gate.snapshot(for: .claude).appIsRunning, "Positive control: running app")
    }
}

// MARK: - AccessibilitySettings

func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("aisl-ax-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let suite = directory.appendingPathComponent("defaults").path
    guard let defaults = UserDefaults(suiteName: suite) else {
        throw Failure(description: "Could not create isolated UserDefaults suite")
    }
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    try body(defaults)
}

func testSettingsDefaultOffAndPersists() throws {
    try withDefaults { defaults in
        try require(AccessibilitySettings.enabledKey == "accessibilityScanEnabled", "Wrong key")
        let settings = AccessibilitySettings(defaults: defaults)
        try require(!settings.isEnabled, "Default must be off")
        settings.isEnabled = true
        try require(AccessibilitySettings(defaults: defaults).isEnabled, "On must persist")
        try require(
            defaults.bool(forKey: AccessibilitySettings.enabledKey),
            "Must be stored under enabledKey in the injected suite"
        )
        settings.isEnabled = false
        try require(!AccessibilitySettings(defaults: defaults).isEnabled, "Off must persist")
    }
}

// MARK: - State derivation

func testStateDisabledRunningIsIdle() throws {
    let backend = SpyBackend()
    backend.trusted = false
    let gate = makeGate(backend, enabled: false)
    for app in AIApp.allCases {
        let state = StateClassifier.classify(gate.snapshot(for: app))
        try require(state == .idle, "\(app): expected idle, got \(state.rawValue)")
    }
    try require(backend.totalCalls == 0, "Backend called")
}

func testStateDisabledUsesLocalSignals() throws {
    let gate = makeGate(SpyBackend(), enabled: false)
    let chat = gate.snapshot(for: .chatGPT)
    let claude = gate.snapshot(for: .claude)
    try require(
        StateClassifier.classify(chat, localChatGPTTurnInProgress: true) == .generating,
        "ChatGPT local turn must report generating"
    )
    try require(
        StateClassifier.classify(claude, localClaudeTurnInProgress: true) == .generating,
        "Claude local turn must report generating"
    )
    try require(
        StateClassifier.classify(claude, localClaudeWaitingForInput: true) == .needsAttention,
        "Claude waiting must report needsAttention"
    )
}

func testStateNotRunningAndUntrusted() throws {
    let off = makeGate(SpyBackend(), enabled: false, running: [:])
    try require(
        StateClassifier.classify(off.snapshot(for: .claude)) == .notRunning,
        "No pid must be notRunning"
    )
    let backend = SpyBackend()
    backend.trusted = false
    backend.result = AccessibilitySnapshot(
        appIsRunning: true, isAccessible: false, processIdentifier: 42, probes: []
    )
    let on = makeGate(backend, enabled: true)
    try require(
        StateClassifier.classify(on.snapshot(for: .claude)) == .inaccessible,
        "Enabled but untrusted must stay inaccessible"
    )
}

// MARK: - ComposerScope fixtures

final class AccessCounter {
    var total = 0
    var bulk = 0
    func reset() { total = 0; bulk = 0 }
}

let counter = AccessCounter()

final class FakeNode: UINode {
    var role: String
    var text: String
    var enabled: Bool?
    var children: [FakeNode]
    /// Sidebar and transcript nodes: a cache hit must never expand these.
    var isBulk = false

    init(_ role: String, _ text: String = "", enabled: Bool? = true, _ children: [FakeNode] = []) {
        self.role = role
        self.text = text
        self.enabled = enabled
        self.children = children
    }

    var childNodes: [FakeNode] {
        counter.total += 1
        if isBulk { counter.bulk += 1 }
        return children
    }

    @discardableResult
    func markBulk() -> FakeNode {
        isBulk = true
        children.forEach { $0.markBulk() }
        return self
    }
}

func group(_ children: [FakeNode]) -> FakeNode { FakeNode("AXGroup", "", children) }
func button(_ text: String, enabled: Bool? = true) -> FakeNode {
    FakeNode("AXButton", text, enabled: enabled)
}
func label(_ text: String) -> FakeNode { FakeNode("AXStaticText", text) }

let sentinelWords = ["network error", "發生錯誤", "正在思考", "Stop", "Allow"]

func sentinelNodes(_ prefix: String) -> [FakeNode] {
    sentinelWords.flatMap { [button($0), label("\(prefix) \($0)"), label($0)] }
}

struct Fixture {
    let window: FakeNode
    let page: FakeNode
    let sidebar: FakeNode
    let search: FakeNode
    let transcript: FakeNode
    let main: FakeNode
    let dock: FakeNode
    let composer: FakeNode
    let inputWrapper: FakeNode
    let input: FakeNode
    let toolbar: FakeNode
}

/// window > web area > `depth` groups > page
///   sidebar > [search field, list > rows]
///   main > [header > Share, scroll area > transcript, dock > composer >
///           [wrapper > text area, toolbar > Send]]
func makeFixture(depth: Int = 45, hasInput: Bool = true, rows: Int = 300) -> Fixture {
    let input = FakeNode("AXTextArea", "Message")
    let inputWrapper = group(hasInput ? [input] : [])
    let toolbar = group([button("Send")])
    let composer = group([inputWrapper, toolbar])
    let dock = group([composer])
    let transcript = FakeNode("AXScrollArea", "", sentinelNodes("reply") + (0..<rows).map {
        group([label("message \($0)")])
    })
    let main = group([group([button("Share")]), transcript, dock])
    let search = FakeNode("AXTextField", "Search")
    let list = FakeNode("AXList", "", sentinelNodes("title") + (0..<rows).map {
        group([button("conversation \($0)")])
    })
    let sidebar = group([search, list])
    sidebar.markBulk()
    transcript.markBulk()
    let page = group([sidebar, main])
    var top = page
    for _ in 0..<depth { top = group([top]) }
    let window = FakeNode("AXWindow", "", [FakeNode("AXWebArea", "", [top])])
    return Fixture(
        window: window, page: page, sidebar: sidebar, search: search, transcript: transcript,
        main: main, dock: dock, composer: composer, inputWrapper: inputWrapper,
        input: input, toolbar: toolbar
    )
}

let start = Date(timeIntervalSince1970: 1_700_000_000)
func later(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

func texts(_ probes: [UIProbe]) -> [String] { probes.map(\.text) }

func classify(_ probes: [UIProbe]) -> ActivityState {
    StateClassifier.classify(AccessibilitySnapshot(
        appIsRunning: true, isAccessible: true, processIdentifier: 1, probes: probes
    ))
}

func scan(_ fixture: Fixture) -> [UIProbe] {
    ComposerScope<FakeNode>().probes(windows: [fixture.window], now: start)
}

func requireNoSentinels(_ probes: [UIProbe]) throws {
    for text in texts(probes) {
        for word in sentinelWords {
            try require(
                !text.localizedCaseInsensitiveContains(word),
                "Sentinel reached the probes: \(text)"
            )
        }
    }
}

// MARK: - ComposerScope

func testScopeFindsControlsInDeepTree() throws {
    for depth in [40, 80] {
        let fixture = makeFixture(depth: depth)
        fixture.toolbar.children = [button("Stop response", enabled: false)]
        let probes = scan(fixture)
        try require(
            probes.contains(UIProbe(role: "AXButton", text: "Stop response", enabled: false)),
            "Depth \(depth): composer button missing or role/enabled changed: \(texts(probes))"
        )
    }
}

func testScopeCollectsOnlyNearbyControls() throws {
    let fixture = makeFixture()
    fixture.dock.children.insert(group([button("Allow once"), button("Deny")]), at: 0)
    fixture.dock.children.insert(label("Something went wrong"), at: 0)
    let found = texts(scan(fixture))
    for expected in ["Send", "Allow once", "Deny", "Something went wrong"] {
        try require(found.contains(expected), "Missing nearby control \(expected): \(found)")
    }
    for excluded in ["Share", "Search", "conversation 0", "message 0"] {
        try require(!found.contains(excluded), "Collected a distant control: \(excluded)")
    }
}

func testScopeExcludesSidebarAndTranscript() throws {
    let probes = scan(makeFixture())
    try require(texts(probes).contains("Send"), "Positive control: composer not found")
    try requireNoSentinels(probes)
    try require(classify(probes) == .idle, "Sentinels changed the state")
}

func testScopeExcludesDraft() throws {
    let fixture = makeFixture()
    fixture.input.text = "network error 發生錯誤 正在思考 Stop Allow"
    fixture.input.children = [group(sentinelNodes("draft"))]
    let probes = scan(fixture)
    try require(texts(probes).contains("Send"), "Positive control: composer not found")
    try requireNoSentinels(probes)
    try require(!texts(probes).contains("Message"), "Input's own text reached the probes")
    try require(classify(probes) == .idle, "Draft changed the state")
}

func testScopeShallowTreeSkipsListAndScrollArea() throws {
    let list = FakeNode("AXList", "", sentinelNodes("title"))
    let transcript = FakeNode("AXScrollArea", "", sentinelNodes("reply"))
    let input = FakeNode("AXTextArea", "draft Stop")
    let window = FakeNode("AXWindow", "", [list, transcript, input, button("Send")])
    let probes = ComposerScope<FakeNode>().probes(windows: [window], now: start)
    try require(texts(probes).contains("Send"), "Positive control: Send missing \(texts(probes))")
    try requireNoSentinels(probes)
}

func testScopeInputInsideScrollArea() throws {
    let fixture = makeFixture()
    fixture.inputWrapper.role = "AXScrollArea"
    fixture.input.text = "Allow"
    let probes = scan(fixture)
    try require(texts(probes).contains("Send"), "Toolbar missing when input is in a scroll area")
    try requireNoSentinels(probes)
}

func testScopePrefersTextAreaOverSearchField() throws {
    for searchFirst in [true, false] {
        let fixture = makeFixture()
        fixture.sidebar.children[0] = group([fixture.search, group([button("Clear search")])])
        if !searchFirst { fixture.page.children = [fixture.main, fixture.sidebar] }
        let found = texts(scan(fixture))
        try require(found.contains("Send"), "Composer not chosen (searchFirst: \(searchFirst))")
        try require(!found.contains("Clear search"), "Search field was treated as the input")
    }
}

func testScopeAcceptsPlainTextField() throws {
    let fixture = makeFixture()
    fixture.input.role = "AXTextField"
    fixture.input.text = "Reply"
    let found = texts(scan(fixture))
    try require(found.contains("Send"), "A non-search text field must count as the input")
    try require(!found.contains("Reply"), "Input's own text reached the probes")
}

func testScopeSearchFieldOnlyIsNotInput() throws {
    for name in ["Search", "搜尋對話"] {
        let fixture = makeFixture(hasInput: false)
        fixture.search.text = name
        fixture.sidebar.children.append(button("New chat"))
        try require(scan(fixture).isEmpty, "\(name) field was treated as the input")
    }
    try require(!scan(makeFixture()).isEmpty, "Positive control: composer not found")
}

func testScopeNoInputReturnsEmpty() throws {
    let scope = ComposerScope<FakeNode>()
    try require(scope.probes(windows: [], now: start).isEmpty, "No windows means no probes")
    try require(scan(makeFixture(hasInput: false)).isEmpty, "No input means no probes")
    try require(!scan(makeFixture()).isEmpty, "Positive control: composer not found")
}

func testScopeFindsInputInSecondWindow() throws {
    let other = FakeNode("AXWindow", "", [button("Preferences")])
    let fixture = makeFixture()
    let found = texts(ComposerScope<FakeNode>().probes(windows: [other, fixture.window], now: start))
    try require(found.contains("Send"), "Composer in the second window was not found")
    try require(!found.contains("Preferences"), "Collected from a window without input")
}

func testScopeCacheHitSkipsFullWalk() throws {
    let fixture = makeFixture()
    let scope = ComposerScope<FakeNode>()
    counter.reset()
    try require(!scope.probes(windows: [fixture.window], now: start).isEmpty, "Not found")
    try require(counter.total > 0, "Counter is not wired")
    for tick in 1...48 {  // 60 s of 1.25 s ticks: the cache does not expire by time
        counter.reset()
        let probes = scope.probes(windows: [fixture.window], now: later(Double(tick) * 1.25))
        try require(texts(probes).contains("Send"), "Tick \(tick): lost the composer")
        try require(counter.bulk == 0, "Tick \(tick): walked sidebar/transcript (\(counter.bulk))")
        try require(counter.total <= 150, "Tick \(tick): \(counter.total) childNodes reads")
    }
}

func testScopeCacheHitReadsCurrentControls() throws {
    let fixture = makeFixture()
    let scope = ComposerScope<FakeNode>()
    try require(classify(scope.probes(windows: [fixture.window], now: start)) == .idle, "Start idle")
    fixture.toolbar.children = [button("Stop")]
    counter.reset()
    let probes = scope.probes(windows: [fixture.window], now: later(1.25))
    try require(classify(probes) == .generating, "Cached old probes instead of the location")
    try require(counter.bulk == 0, "Re-walked the tree to see a new button")
}

func testScopeNotFoundIsThrottled() throws {
    let fixture = makeFixture(hasInput: false)
    let scope = ComposerScope<FakeNode>()
    counter.reset()
    try require(scope.probes(windows: [fixture.window], now: start).isEmpty, "No input")
    try require(counter.bulk > 0, "First call must search the whole tree")
    for seconds in [1.25, 2.5, 3.75, 4.9] {
        counter.reset()
        try require(scope.probes(windows: [fixture.window], now: later(seconds)).isEmpty, "Empty")
        try require(counter.bulk == 0, "Full search repeated after \(seconds) s")
    }
    counter.reset()
    _ = scope.probes(windows: [fixture.window], now: later(5.5))
    try require(counter.bulk > 0, "Must search again after 5 s")
}

func testScopeInputAppearingLaterIsFound() throws {
    let fixture = makeFixture(hasInput: false)
    let scope = ComposerScope<FakeNode>()
    _ = scope.probes(windows: [fixture.window], now: start)
    fixture.inputWrapper.children = [fixture.input]
    try require(
        scope.probes(windows: [fixture.window], now: later(2.5)).isEmpty,
        "Searched again inside the 5 s window"
    )
    try require(
        texts(scope.probes(windows: [fixture.window], now: later(6))).contains("Send"),
        "Input not found after 5 s"
    )
}

/// Mimics a destroyed AX element (empty role) that left the tree.
func destroyInput(_ fixture: Fixture) {
    fixture.input.role = ""
    fixture.inputWrapper.children = []
    fixture.main.children.removeAll { $0 === fixture.dock }
}

func testScopeStaleCacheIsRelocated() throws {
    let fixture = makeFixture()
    let scope = ComposerScope<FakeNode>()
    try require(!scope.probes(windows: [fixture.window], now: start).isEmpty, "Not found")
    destroyInput(fixture)
    let newComposer = group([group([FakeNode("AXTextArea")]), group([button("Send new")])])
    fixture.page.children.append(group([group([group([newComposer])])]))
    let found = texts(scope.probes(windows: [fixture.window], now: later(1.25)))
    try require(found.contains("Send new"), "Did not relocate the moved input: \(found)")
    try require(!found.contains("Send"), "Returned controls from the removed composer")
}

func testScopeLostInputThenThrottled() throws {
    let fixture = makeFixture()
    let scope = ComposerScope<FakeNode>()
    try require(!scope.probes(windows: [fixture.window], now: start).isEmpty, "Not found")
    destroyInput(fixture)
    counter.reset()
    try require(scope.probes(windows: [fixture.window], now: later(1.25)).isEmpty, "Stale probes")
    try require(counter.bulk > 0, "Losing the input must trigger one new search")
    counter.reset()
    try require(scope.probes(windows: [fixture.window], now: later(2.5)).isEmpty, "Stale probes")
    try require(counter.bulk == 0, "Full search repeated inside 5 s")
}

func testScopeReplacedWindowIsRelocated() throws {
    let old = makeFixture(depth: 40)
    let new = makeFixture(depth: 42)
    new.toolbar.children = [button("Send new")]
    let scope = ComposerScope<FakeNode>()
    try require(!scope.probes(windows: [old.window], now: start).isEmpty, "Not found")
    let found = texts(scope.probes(windows: [new.window], now: later(1.25)))
    try require(found.contains("Send new"), "Kept using the old window: \(found)")
    try require(!found.contains("Send"), "Returned controls from the old window")
}

// MARK: - ComposerScope: Chromium-like trees (added at acceptance)

/// Chromium exposes plain containers, including scrollable ones, as groups.
func wrap(_ node: FakeNode, _ layers: Int) -> FakeNode {
    var top = node
    for _ in 0..<layers { top = group([top]) }
    return top
}

func chromeTranscript(_ rows: Int) -> FakeNode {
    group(sentinelNodes("reply") + (0..<rows).map { group([label("message \($0)")]) }).markBulk()
}

func card(_ extraNodes: Int = 0) -> FakeNode {
    group([button("Allow once"), button("Deny")] + (0..<extraNodes).map { label("token \($0)") })
}

func windowOf(_ content: FakeNode) -> FakeNode {
    FakeNode("AXWindow", "", [FakeNode("AXWebArea", "", [wrap(content, 20)])])
}

func scanWindow(_ content: FakeNode) -> [UIProbe] {
    ComposerScope<FakeNode>().probes(windows: [windowOf(content)], now: start)
}

/// The closest ancestor of the input that holds a button is `level` steps up.
func boxWithButton(level: Int) -> FakeNode {
    group([wrap(FakeNode("AXTextArea", "draft Stop"), level - 1), button("Send")])
}

func testScopeChromiumWrappers() throws {
    for layers in 1...8 {
        let box = group([
            wrap(FakeNode("AXTextArea", "draft Stop"), layers),
            wrap(button("Send"), layers)
        ])
        let dock = group([wrap(card(), 3), box])
        let found = scanWindow(group([chromeTranscript(300), dock]))
        for expected in ["Send", "Allow once", "Deny"] {
            try require(texts(found).contains(expected), "\(layers) layers: missing \(expected)")
        }
        try requireNoSentinels(found.filter { $0.text != "Allow once" })  // the card's own
        try require(classify(found) == .needsAttention, "\(layers) layers: card not reported")
    }
}

/// Collected subtree = closest ancestor with a button, plus exactly one level.
func testScopeClimbsOneLevelAboveButtons() throws {
    for level in [1, 4, 10] {
        let inside = group([button("Nearby"), boxWithButton(level: level)])
        let found = texts(scanWindow(group([button("Outside"), inside])))
        try require(found.contains("Send") && found.contains("Nearby"), "Level \(level): \(found)")
        try require(!found.contains("Outside"), "Level \(level): climbed two levels")
    }
}

/// The button search stops at 10 levels; with the extra level, 11 is reached.
func testScopeButtonSearchLimit() throws {
    for level in [10, 11] {
        let found = texts(scanWindow(group([boxWithButton(level: level)])))
        try require(found.contains("Send"), "Level \(level): button not reached")
    }
    let beyond = texts(scanWindow(group([boxWithButton(level: 12)])))
    try require(!beyond.contains("Send"), "Level 12 is past the limit: \(beyond)")
}

func testScopeOuterSiblingSizeLimit() throws {
    func found(_ cardNode: FakeNode) -> ActivityState {
        classify(scanWindow(group([cardNode, boxWithButton(level: 2)])))
    }
    // card() is 3 nodes, so 77 extra nodes make exactly 80.
    try require(found(card(77)) == .needsAttention, "An 80 node card must be collected")
    try require(found(card(78)) == .idle, "An 81 node sibling is treated as transcript")
}

func testScopeSidebarTwoLevelsAway() throws {
    let smallSidebar = group([button("New chat"), FakeNode("AXList", "", sentinelNodes("title"))])
    try requireNoSentinels(scanWindow(group([smallSidebar, boxWithButton(level: 1)])))
    let largeSidebar = group(sentinelNodes("title") + (0..<100).map { button("chat \($0)") })
    let found = scanWindow(group([largeSidebar, boxWithButton(level: 1)]))
    try require(texts(found).contains("Send"), "Positive control: composer not found")
    try requireNoSentinels(found)
}

/// A composer without any button must not widen the scope into the transcript.
func testScopeNoButtonNearInput() throws {
    let composer = wrap(FakeNode("AXTextArea", "draft"), 2)
    let page = group([group([button("Share")]), chromeTranscript(300), wrap(composer, 1)])
    let found = scanWindow(page)
    try requireNoSentinels(found)
    try require(classify(found) == .idle, "Transcript changed the state")
}

func testScopeCardAppearingAfterCaching() throws {
    let dock = group([boxWithButton(level: 1)])
    let window = windowOf(group([chromeTranscript(300), dock]))
    let scope = ComposerScope<FakeNode>()
    try require(classify(scope.probes(windows: [window], now: start)) == .idle, "Start idle")
    dock.children.insert(card(), at: 0)  // shifts the cached child indexes
    let found = scope.probes(windows: [window], now: later(1.25))
    try require(classify(found) == .needsAttention, "New card missed: \(texts(found))")
}

/// Even with the transcript as a direct sibling, a cache hit only samples it.
func testScopeCacheHitBoundedInChromiumTree() throws {
    let window = windowOf(group([chromeTranscript(3_000), boxWithButton(level: 1)]))
    let scope = ComposerScope<FakeNode>()
    _ = scope.probes(windows: [window], now: start)
    counter.reset()
    try require(texts(scope.probes(windows: [window], now: later(1.25))).contains("Send"), "Lost")
    try require(counter.total <= 150, "\(counter.total) childNodes reads on a cache hit")
}

/// Many non-button nodes ahead of the toolbar exhaust the button search and
/// widen the scope; the transcript must still stay out.
func testScopeManyNodesBeforeToolbar() throws {
    let chips = group((0..<90).map { label("chip \($0)") })
    let box = group([wrap(FakeNode("AXTextArea", "draft"), 1), chips, button("Send")])
    let found = scanWindow(group([chromeTranscript(300), box]))
    try require(texts(found).contains("Send"), "Positive control: composer not found")
    try requireNoSentinels(found)
    try require(classify(found) == .idle, "Transcript changed the state")
}

/// Located before the toolbar had a button, so a wide scope gets cached.
func testScopeButtonsAppearingAfterWideScope() throws {
    let toolbar = group([])
    let composer = group([group([FakeNode("AXTextArea")]), toolbar])
    let window = windowOf(group([button("Share"), chromeTranscript(300), composer]))
    let scope = ComposerScope<FakeNode>()
    let before = scope.probes(windows: [window], now: start)
    try requireNoSentinels(before)
    toolbar.children = [button("Send")]
    let after = scope.probes(windows: [window], now: later(1.25))
    try require(texts(after).contains("Send"), "New toolbar button missed: \(texts(after))")
    try requireNoSentinels(after)
}

/// Only the input's direct parent is read without a size limit.
func testScopeSizeLimitAboveInputParent() throws {
    let filler = (0..<100).map { label("token \($0)") }
    let sameParent = group([FakeNode("AXTextArea"), group(filler + [button("Stop")])])
    try require(
        classify(scanWindow(group([sameParent]))) == .generating,
        "A large sibling inside the input's parent must be read"
    )
    let higher = group([group([FakeNode("AXTextArea")]), group(filler + [button("Stop")])])
    try require(
        classify(scanWindow(group([higher]))) == .idle,
        "A large sibling above the input's parent is treated as transcript"
    )
}

// MARK: - StateClassifier

/// Known limitation: a shortcut hint in the label defeats the whole-label match
/// of reject choices, so an ordinary action next to it is not reported.
func testRejectWithShortcutHintIsNotRecognised() throws {
    try requireStates([["Continue", "Deny esc"], ["Confirm", "Reject ⌘⌫"]], .idle)
    try requireStates([["Allow once ⏎", "Deny esc"]], .needsAttention)
}

func state(_ buttons: [String], enabled: Bool? = true) -> ActivityState {
    classify(buttons.map { UIProbe(role: "AXButton", text: $0, enabled: enabled) })
}

/// Runs every row and reports all mismatches at once.
func requireStates(_ rows: [[String]], _ expected: ActivityState) throws {
    let wrong = rows.filter { state($0) != expected }
    try require(
        wrong.isEmpty,
        "Expected \(expected.rawValue), wrong for: \(wrong.map { "\($0) -> \(state($0).rawValue)" })"
    )
}

let ordinaryActions = [
    "continue", "Continue", "CONTINUE", "  Continue  ", "Continue button",
    "skip", "Skip button", "review", "Review button", "confirm", "Confirm",
    "繼續", " 略過 ", "確認", "確認執行 button"
]
let rejectActions = [
    "deny", "Deny", "DENY button", "  Reject  ", "reject", "don't allow", "Don't Allow",
    "Don’t allow", "拒絕", " 不允許 "
]
let standaloneActions = [
    "allow", "Allow", "ALLOW", "  Allow  ", "Allow once", "Allow once button",
    "Always Allow", "approve", "Approve button", "Review action", "Run command",
    "允許", "允許一次", " 批准 ", "核准", "執行指令"
]

func testOrdinaryActionsAloneAreIdle() throws {
    try requireStates(ordinaryActions.map { [$0] }, .idle)
    try requireStates([["Continue", "Skip"], ["繼續", "取消"], ["Confirm", "Cancel"]], .idle)
}

func testOrdinaryActionsWithRejectNeedAttention() throws {
    let rows = ordinaryActions.flatMap { action in rejectActions.map { [action, $0] } }
    try requireStates(rows, .needsAttention)
    try requireStates([["Deny", "Continue"]], .needsAttention)  // order does not matter
}

func testRejectAloneIsIdle() throws {
    try requireStates(rejectActions.map { [$0] }, .idle)
}

func testStandaloneActionsNeedAttention() throws {
    try requireStates(standaloneActions.map { [$0] }, .needsAttention)
}

func testLookalikeLabelsAreIdle() throws {
    try requireStates([
        ["Allowlist settings"], ["Idle Allow camera button"],
        ["More options for 核准流程 pop up button"], ["Idle Continue the story", "Deny"],
        ["Allow " + String(repeating: "x", count: 80)]
    ], .idle)
}

func testDisabledButtonsAreIgnored() throws {
    try require(state(["Allow"], enabled: false) == .idle, "Disabled Allow must be ignored")
    try require(state(["Stop"], enabled: false) == .idle, "Disabled Stop must be ignored")
    try require(state(["Allow"], enabled: nil) == .needsAttention, "Unknown enabled counts")
    func pair(_ first: Bool, _ second: Bool) -> ActivityState {
        classify([
            UIProbe(role: "AXButton", text: "Continue", enabled: first),
            UIProbe(role: "AXButton", text: "Deny", enabled: second)
        ])
    }
    try require(pair(true, true) == .needsAttention, "Both enabled must need attention")
    try require(pair(true, false) == .idle, "Disabled Deny must not qualify Continue")
    try require(pair(false, true) == .idle, "Disabled Continue must not count")
}

func testNonButtonsDoNotQualify() throws {
    try require(
        classify([UIProbe(role: "AXStaticText", text: "Allow", enabled: nil)]) == .idle,
        "Static text Allow is not an action"
    )
    let mixed = [UIProbe(role: "AXButton", text: "Continue", enabled: true)]
    try require(
        classify(mixed + [UIProbe(role: "AXStaticText", text: "Deny", enabled: nil)]) == .idle,
        "Static text Deny must not qualify Continue"
    )
    try require(
        classify(mixed + [UIProbe(role: "AXPopUpButton", text: "Deny", enabled: true)])
            == .needsAttention,
        "A pop up button is a button"
    )
}

func testStopVariantsAreGenerating() throws {
    let labels = [
        "Stop", "STOP", "  stop  ", "Stop button", "Stop generating", "Stop response",
        "Stop Response button", "Stop streaming", "Stop answering", "Stop responding",
        "停止", " 停止生成 ", "停止回應", "停止回答"
    ]
    try requireStates(labels.map { [$0] }, .generating)
}

func testNonGenerationStopsAreIdle() throws {
    let labels = [
        "Stop dictation", "STOP DICTATION", "  Stop dictation button  ", "Stop recording",
        "Stop voice", "Stop voice mode", "Stop sharing", "停止聽寫", "停止錄音",
        "Idle Stop response button"
    ]
    try requireStates(labels.map { [$0] }, .idle)
}

func testCancelLabelsMustMatchWhole() throws {
    try requireStates([
        "Cancel generation", "cancel generation", "Cancel response button", "取消生成", "取消回應"
    ].map { [$0] }, .generating)
    try requireStates([
        "Cancel", "Cancel upload", "Cancel generation settings", "取消", "取消上傳"
    ].map { [$0] }, .idle)
}

// MARK: - AIApp.matches

struct MatchRow {
    let name: String?
    let bundle: String?
    let chatGPT: Bool
    let claude: Bool
}

func requireMatches(_ rows: [MatchRow]) throws {
    var wrong: [String] = []
    for row in rows {
        for (app, expected) in [(AIApp.chatGPT, row.chatGPT), (AIApp.claude, row.claude)]
        where app.matches(localizedName: row.name, bundleIdentifier: row.bundle) != expected {
            wrong.append("\(app.rawValue)(\(row.name ?? "nil"), \(row.bundle ?? "nil")) != \(expected)")
        }
    }
    try require(wrong.isEmpty, "Wrong matches: \(wrong)")
}

func testMatchesBundleIdentifiers() throws {
    var rows: [MatchRow] = []
    for name in [String?.none, "", "Something else"] {
        rows += [
            MatchRow(name: name, bundle: "com.openai.codex", chatGPT: true, claude: false),
            MatchRow(name: name, bundle: "com.openai.chat", chatGPT: true, claude: false),
            MatchRow(name: name, bundle: "com.anthropic.claudefordesktop", chatGPT: false, claude: true)
        ]
    }
    rows += [
        MatchRow(name: nil, bundle: "com.openai.Codex", chatGPT: true, claude: false),
        MatchRow(name: nil, bundle: "com.anthropic.ClaudeForDesktop", chatGPT: false, claude: true)
    ]
    try requireMatches(rows)
}

func testMatchesExactDisplayName() throws {
    try requireMatches([
        MatchRow(name: "ChatGPT", bundle: nil, chatGPT: true, claude: false),
        MatchRow(name: "Claude", bundle: nil, chatGPT: false, claude: true),
        MatchRow(name: "ChatGPT", bundle: "com.example.other", chatGPT: true, claude: false),
        MatchRow(name: "ChatGPT", bundle: "com.openai.atlas", chatGPT: true, claude: false),
        MatchRow(name: "Claude", bundle: "com.example.other", chatGPT: false, claude: true)
    ])
}

func testMatchesRejectsEverythingElse() throws {
    var rows = [
        "com.openai.atlas", "com.openai.sora", "com.openai.codex.helper", "com.openai.chatx",
        "com.openai", "com.anthropic.claudefordesktop.helper", "com.anthropic.other",
        "com.example.chatgpt", "com.example.claude", ""
    ].map { MatchRow(name: nil, bundle: $0, chatGPT: false, claude: false) }
    rows += [
        "ChatGPT Atlas", "chatgpt", "CHATGPT", " ChatGPT ", "Claude Helper", "claude",
        "Claude Code", ""
    ].map { MatchRow(name: $0, bundle: nil, chatGPT: false, claude: false) }
    rows.append(MatchRow(name: nil, bundle: nil, chatGPT: false, claude: false))
    rows.append(MatchRow(
        name: "ChatGPT Atlas", bundle: "com.openai.atlas", chatGPT: false, claude: false
    ))
    try requireMatches(rows)
    // Positive control: a matcher that always says false must not pass.
    try require(
        AIApp.chatGPT.matches(localizedName: "ChatGPT", bundleIdentifier: nil),
        "Positive control failed: nothing matches"
    )
}

// MARK: - Wiring (source inspection; AppMonitor and views cannot run safely here)

func source(_ name: String) throws -> String {
    try String(
        contentsOf: projectDirectory.appendingPathComponent("Sources/AIStatusLight/\(name)"),
        encoding: .utf8
    )
}

func testWiringAppMonitorUsesGate() throws {
    let monitor = try source("AppMonitor.swift")
    for required in [
        "AccessibilityGate", "AccessibilitySettings", "accessibilityScanEnabled",
        "gate.snapshot(for:", "gate.isTrusted", "gate.requestTrustPrompt()"
    ] {
        try require(monitor.contains(required), "AppMonitor is missing \(required)")
    }
    for forbidden in ["scanner.snapshot", "scanner.isTrusted", "scanner.requestTrustPrompt"] {
        try require(!monitor.contains(forbidden), "AppMonitor bypasses the gate: \(forbidden)")
    }
}

func testWiringDashboardToggle() throws {
    try require(
        try source("DashboardView.swift").contains("$monitor.accessibilityScanEnabled"),
        "DashboardView has no toggle bound to accessibilityScanEnabled"
    )
}

func testWiringScanner() throws {
    let scanner = try source("AccessibilityScanner.swift")
    for required in ["AccessibilityBackend", "ComposerScope"] {
        try require(scanner.contains(required), "AccessibilityScanner is missing \(required)")
    }
    let all = try scanner + source("AppMonitor.swift")
    try require(all.contains(".matches(localizedName:"), "Running apps are not found via matches")
    try require(!all.contains("bundleHints"), "Substring bundle hints are still used")
}

func testWiringAXStaysInScanner() throws {
    let directory = projectDirectory.appendingPathComponent("Sources/AIStatusLight")
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
    where name.hasSuffix(".swift") && name != "AccessibilityScanner.swift" {
        let code = try source(name)
        for api in ["AXUIElement", "AXIsProcessTrusted", "kAXTrustedCheckOptionPrompt"] {
            try require(!code.contains(api), "\(name) calls \(api) outside the scanner")
        }
    }
}

/// The scanner exists only as the gate's backend, so switching the gate off
/// really cuts every route to the AX API.
func testWiringScannerOnlyBehindGate() throws {
    let monitor = try source("AppMonitor.swift")
    try require(
        monitor.components(separatedBy: "AccessibilityScanner(").count == 2
            && monitor.contains("backend: AccessibilityScanner()"),
        "AccessibilityScanner is constructed outside the gate"
    )
}

// MARK: - Runner

let tests: [(id: String, body: () throws -> Void)] = [
    ("G-01 testGateStartsDisabled", testGateStartsDisabled),
    ("G-02 testGateDisabledTrustIsFalseWithoutBackend", testGateDisabledTrustIsFalseWithoutBackend),
    ("G-03 testGateTrustPrompt", testGateTrustPrompt),
    ("G-04 testGateDisabledSnapshotWithoutBackend", testGateDisabledSnapshotWithoutBackend),
    ("G-05 testGateEnabledSnapshotForwards", testGateEnabledSnapshotForwards),
    ("G-06 testGateToggleOffStopsCalls", testGateToggleOffStopsCalls),
    ("G-07 testGateAppNotRunning", testGateAppNotRunning),
    ("P-01 testSettingsDefaultOffAndPersists", testSettingsDefaultOffAndPersists),
    ("D-01 testStateDisabledRunningIsIdle", testStateDisabledRunningIsIdle),
    ("D-02 testStateDisabledUsesLocalSignals", testStateDisabledUsesLocalSignals),
    ("D-03 testStateNotRunningAndUntrusted", testStateNotRunningAndUntrusted),
    ("S-01 testScopeFindsControlsInDeepTree", testScopeFindsControlsInDeepTree),
    ("S-02 testScopeCollectsOnlyNearbyControls", testScopeCollectsOnlyNearbyControls),
    ("S-03 testScopeExcludesSidebarAndTranscript", testScopeExcludesSidebarAndTranscript),
    ("S-04 testScopeExcludesDraft", testScopeExcludesDraft),
    ("S-05 testScopeShallowTreeSkipsListAndScrollArea", testScopeShallowTreeSkipsListAndScrollArea),
    ("S-06 testScopeInputInsideScrollArea", testScopeInputInsideScrollArea),
    ("S-07 testScopePrefersTextAreaOverSearchField", testScopePrefersTextAreaOverSearchField),
    ("S-08 testScopeAcceptsPlainTextField", testScopeAcceptsPlainTextField),
    ("S-09 testScopeSearchFieldOnlyIsNotInput", testScopeSearchFieldOnlyIsNotInput),
    ("S-10 testScopeNoInputReturnsEmpty", testScopeNoInputReturnsEmpty),
    ("S-11 testScopeFindsInputInSecondWindow", testScopeFindsInputInSecondWindow),
    ("C-01 testScopeCacheHitSkipsFullWalk", testScopeCacheHitSkipsFullWalk),
    ("C-02 testScopeCacheHitReadsCurrentControls", testScopeCacheHitReadsCurrentControls),
    ("C-03 testScopeNotFoundIsThrottled", testScopeNotFoundIsThrottled),
    ("C-04 testScopeInputAppearingLaterIsFound", testScopeInputAppearingLaterIsFound),
    ("C-05 testScopeStaleCacheIsRelocated", testScopeStaleCacheIsRelocated),
    ("C-06 testScopeLostInputThenThrottled", testScopeLostInputThenThrottled),
    ("C-07 testScopeReplacedWindowIsRelocated", testScopeReplacedWindowIsRelocated),
    ("A-01 testOrdinaryActionsAloneAreIdle", testOrdinaryActionsAloneAreIdle),
    ("A-02 testOrdinaryActionsWithRejectNeedAttention", testOrdinaryActionsWithRejectNeedAttention),
    ("A-03 testRejectAloneIsIdle", testRejectAloneIsIdle),
    ("A-04 testStandaloneActionsNeedAttention", testStandaloneActionsNeedAttention),
    ("A-05 testLookalikeLabelsAreIdle", testLookalikeLabelsAreIdle),
    ("A-06 testDisabledButtonsAreIgnored", testDisabledButtonsAreIgnored),
    ("A-07 testNonButtonsDoNotQualify", testNonButtonsDoNotQualify),
    ("R-01 testStopVariantsAreGenerating", testStopVariantsAreGenerating),
    ("R-02 testNonGenerationStopsAreIdle", testNonGenerationStopsAreIdle),
    ("M-01 testMatchesBundleIdentifiers", testMatchesBundleIdentifiers),
    ("M-02 testMatchesExactDisplayName", testMatchesExactDisplayName),
    ("M-03 testMatchesRejectsEverythingElse", testMatchesRejectsEverythingElse),
    ("W-01 testWiringAppMonitorUsesGate", testWiringAppMonitorUsesGate),
    ("W-02 testWiringDashboardToggle", testWiringDashboardToggle),
    ("W-03 testWiringScanner", testWiringScanner),
    ("W-04 testWiringAXStaysInScanner", testWiringAXStaysInScanner),
    ("S-12 testScopeChromiumWrappers", testScopeChromiumWrappers),
    ("S-13 testScopeClimbsOneLevelAboveButtons", testScopeClimbsOneLevelAboveButtons),
    ("S-14 testScopeButtonSearchLimit", testScopeButtonSearchLimit),
    ("S-15 testScopeOuterSiblingSizeLimit", testScopeOuterSiblingSizeLimit),
    ("S-16 testScopeSidebarTwoLevelsAway", testScopeSidebarTwoLevelsAway),
    ("S-17 testScopeNoButtonNearInput", testScopeNoButtonNearInput),
    ("C-08 testScopeCardAppearingAfterCaching", testScopeCardAppearingAfterCaching),
    ("C-09 testScopeCacheHitBoundedInChromiumTree", testScopeCacheHitBoundedInChromiumTree),
    ("R-03 testCancelLabelsMustMatchWhole", testCancelLabelsMustMatchWhole),
    ("W-05 testWiringScannerOnlyBehindGate", testWiringScannerOnlyBehindGate),
    ("S-18 testScopeManyNodesBeforeToolbar", testScopeManyNodesBeforeToolbar),
    ("S-19 testScopeButtonsAppearingAfterWideScope", testScopeButtonsAppearingAfterWideScope),
    ("S-20 testScopeSizeLimitAboveInputParent", testScopeSizeLimitAboveInputParent),
    ("A-08 testRejectWithShortcutHintIsNotRecognised", testRejectWithShortcutHintIsNotRecognised)
]

var failed = 0
for (id, body) in tests {
    do {
        try body()
        print("  PASS  \(id)")
    } catch {
        failed += 1
        let message = "\(error)"
        print("  FAIL  \(id): \(message.count > 300 ? String(message.prefix(300)) + "…" : message)")
    }
}
print("AX optional verification: \(tests.count) tests, \(failed) failed")
exit(failed == 0 ? 0 : 1)
