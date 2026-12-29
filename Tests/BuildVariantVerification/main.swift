// The release and TEST builds must not disturb each other
// (docs/test-specs/release-build.md). Everything runs in a temporary directory.
import Foundation

struct Failure: Error, CustomStringConvertible { let description: String }

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
}

let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("aisl-variant-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: root) }

func sandbox() throws -> (home: URL, release: URL, test: URL) {
    let home = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let support = home.appendingPathComponent("Application Support", isDirectory: true)
    return (
        home,
        support.appendingPathComponent(AppVariant.release.name, isDirectory: true),
        support.appendingPathComponent(AppVariant.test.name, isDirectory: true)
    )
}

var failed = 0
func test(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        print("PASS \(name)")
    } catch {
        failed += 1
        print("FAIL \(name): \(error)")
    }
}

test("BV-01 variant follows the bundle name") {
    try require(AppVariant.named("AI Status Light") == .release, "release name")
    try require(AppVariant.named("TEST AI Status Light") == .test, "test name")
    try require(AppVariant.named(nil) == .release, "unbundled run")
    try require(AppVariant.named("something else") == .release, "unknown name")
    try require(AppVariant.release.name != AppVariant.test.name, "shared directory")
    try require(AppVariant.release.statusFilePath == "/tmp/ai-status-light.json", "release status file")
    try require(AppVariant.test.statusFilePath == "/tmp/ai-status-light-test.json", "test status file")
}

test("BV-02 uninstalling one build's hooks keeps the other's") {
    for removeRelease in [true, false] {
        let box = try sandbox()
        let release = HookInstaller(homeDirectory: box.home, supportDirectory: box.release)
        let testBuild = HookInstaller(homeDirectory: box.home, supportDirectory: box.test)
        for tool in AgentTool.allCases {
            try release.install(tool)
            try testBuild.install(tool)
            try require(release.isInstalled(tool) && testBuild.isInstalled(tool), "both installed")
            let (gone, kept) = removeRelease ? (release, testBuild) : (testBuild, release)
            try gone.uninstall(tool)
            try require(!gone.isInstalled(tool), "removed build still installed")
            try require(kept.isInstalled(tool), "other build's hooks were removed")
        }
    }
}

test("BV-03 one build's hooks do not count for the other") {
    for releaseFirst in [true, false] {
        let box = try sandbox()
        let release = HookInstaller(homeDirectory: box.home, supportDirectory: box.release)
        let testBuild = HookInstaller(homeDirectory: box.home, supportDirectory: box.test)
        let (installed, other) = releaseFirst ? (release, testBuild) : (testBuild, release)
        try installed.install(.claude)
        try require(!other.isInstalled(.claude), "counted the other build's hooks")
    }
}

test("BV-04 a second bridge is refused instead of looping") {
    for releaseFirst in [true, false] {
        let box = try sandbox()
        let settings = box.home.appendingPathComponent("settings.json")
        try Data(#"{"statusLine":{"type":"command","command":"echo mine"}}"#.utf8)
            .write(to: settings)
        let release = ClaudeStatuslineBridge(settingsURL: settings, supportDirectory: box.release)
        let testBuild = ClaudeStatuslineBridge(settingsURL: settings, supportDirectory: box.test)
        let (first, second) = releaseFirst ? (release, testBuild) : (testBuild, release)
        try first.install()
        let before = try Data(contentsOf: settings)
        do {
            try second.install()
            throw Failure(description: "second bridge was installed")
        } catch ClaudeStatuslineBridge.BridgeError.otherBuildInstalled {}
        try require(try Data(contentsOf: settings) == before, "settings changed")
        try require(first.isInstalled(), "first bridge lost")
    }
}

if failed > 0 { exit(1) }
print("Build variant verification passed")
