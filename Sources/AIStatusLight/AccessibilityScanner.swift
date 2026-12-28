import AppKit
import ApplicationServices
import Darwin
import Foundation

enum RunningApps {
    static func processIdentifier(for target: AIApp) -> Int32? {
        let regular = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
        }
        // A bundle identifier match wins over a mere display name match.
        let match = regular.first {
            target.matches(localizedName: nil, bundleIdentifier: $0.bundleIdentifier)
        } ?? regular.first {
            target.matches(localizedName: $0.localizedName, bundleIdentifier: $0.bundleIdentifier)
        }
        return match?.processIdentifier
    }
}

final class AccessibilityScanner: AccessibilityBackend {
    private final class Scopes {
        let pid: Int32
        let tree = ComposerScope<AXNode>()
        let hitTest = ComposerScope<AXNode>()
        var hitTestRoots: [AXNode] = []
        var lastHitTest = Date.distantPast

        init(pid: Int32) {
            self.pid = pid
        }
    }

    private var scopes: [AIApp: Scopes] = [:]

    var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    func requestTrustPrompt() {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func snapshot(for target: AIApp, processIdentifier: Int32) -> AccessibilitySnapshot {
        guard isTrusted else {
            return AccessibilitySnapshot(
                appIsRunning: true,
                isAccessible: false,
                processIdentifier: processIdentifier,
                probes: []
            )
        }

        let root = AXUIElementCreateApplication(processIdentifier)
        // A hung app must not freeze our main thread for the 6 s default.
        // Only the system-wide element applies the timeout to every element.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        // Electron delays building its Chromium accessibility tree until an
        // assistive client opts in. Claude Desktop otherwise exposes only its
        // native window and menu bar, which makes generation impossible to see.
        let manualAccessibilityResult = AXUIElementSetAttributeValue(
            root,
            "AXManualAccessibility" as CFString,
            true as CFTypeRef
        )
        if manualAccessibilityResult != .success {
            // Some Electron releases advertise AXManualAccessibility but reject
            // writes. This private Chromium switch is the established fallback.
            _ = AXUIElementSetAttributeValue(
                root,
                "AXEnhancedUserInterface" as CFString,
                true as CFTypeRef
            )
        }

        let scope: Scopes
        if let existing = scopes[target], existing.pid == processIdentifier {
            scope = existing
        } else {
            scope = Scopes(pid: processIdentifier)
            scopes[target] = scope
        }

        // Chromium's web content can live in a renderer helper instead of the
        // Electron browser process, so direct helpers are extra roots.
        let windows = AXNode(element: root).elements(kAXWindowsAttribute)
        let helpers = childProcessIdentifiers(of: processIdentifier)
            .map { AXNode(element: AXUIElementCreateApplication($0)) }
        let now = Date()
        var probes = scope.tree.probes(windows: windows + helpers, now: now)
        if probes.isEmpty {
            if now.timeIntervalSince(scope.lastHitTest) >= 5 {
                scope.lastHitTest = now
                scope.hitTestRoots = hitTestedWebAreas(root, windows: windows)
            }
            probes = scope.hitTest.probes(windows: scope.hitTestRoots, now: now)
        }

        return AccessibilitySnapshot(
            appIsRunning: true,
            isAccessible: true,
            processIdentifier: processIdentifier,
            probes: probes
        )
    }

    /// Some Electron web areas are not reachable from the root but do answer a
    /// hit test, so sample the places where a composer can be.
    private func hitTestedWebAreas(_ application: AXUIElement, windows: [AXNode]) -> [AXNode] {
        var found: [AXNode] = []
        for window in windows.prefix(3) {
            guard let frame = window.frame else { continue }
            for (x, y) in [(0.5, 0.92), (0.65, 0.92), (0.5, 0.5)] {
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(
                    application,
                    Float(frame.minX + frame.width * x),
                    Float(frame.minY + frame.height * y),
                    &hit
                ) == .success else { continue }

                var current = hit.map(AXNode.init(element:))
                for _ in 0..<40 {
                    guard let node = current else { break }
                    if node.role == "AXWebArea" {
                        if !found.contains(where: { CFEqual($0.element, node.element) }) {
                            found.append(node)
                        }
                        break
                    }
                    current = node.parent
                }
            }
        }
        return found
    }

    private func childProcessIdentifiers(of parentPID: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 128)
        // Returns the number of processes, not bytes.
        let result = buffer.withUnsafeMutableBytes { rawBuffer in
            proc_listchildpids(parentPID, rawBuffer.baseAddress, Int32(rawBuffer.count))
        }
        guard result > 0 else { return [] }
        let count = min(Int(result), buffer.count)
        return Array(buffer.prefix(count)).filter { $0 > 0 }
    }
}

private struct AXNode: UINode {
    private static let maxTextLength = 180

    let element: AXUIElement

    var role: String {
        string(kAXRoleAttribute) ?? ""
    }

    /// The label alone, so the classifier can compare whole labels.
    var text: String {
        // Placeholder before value, so a search field with a query in it is
        // still recognised; help covers buttons named only by their tooltip.
        let names = [
            kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
            kAXValueAttribute, kAXHelpAttribute
        ]
        for name in names {
            if let value = string(name)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty, value.count <= Self.maxTextLength {
                return value
            }
        }
        return ""
    }

    var enabled: Bool? {
        (attribute(kAXEnabledAttribute) as? NSNumber)?.boolValue
    }

    var childNodes: [AXNode] {
        elements(kAXChildrenAttribute)
    }

    var parent: AXNode? {
        guard let value = attribute(kAXParentAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXNode(element: unsafeBitCast(value, to: AXUIElement.self))
    }

    var frame: CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard read(kAXPositionAttribute, .cgPoint, into: &origin),
              read(kAXSizeAttribute, .cgSize, into: &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func read<T>(_ name: String, _ type: AXValueType, into result: inout T) -> Bool {
        guard let value = attribute(name), CFGetTypeID(value) == AXValueGetTypeID() else {
            return false
        }
        return withUnsafeMutableBytes(of: &result) { buffer in
            guard let base = buffer.baseAddress else { return false }
            return AXValueGetValue(unsafeBitCast(value, to: AXValue.self), type, base)
        }
    }

    func elements(_ name: String) -> [AXNode] {
        (attribute(name) as? [AXUIElement])?.map(AXNode.init(element:)) ?? []
    }

    private func attribute(_ name: String) -> AnyObject? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard result == .success else { return nil }
        return value
    }

    private func string(_ name: String) -> String? {
        attribute(name) as? String
    }
}
