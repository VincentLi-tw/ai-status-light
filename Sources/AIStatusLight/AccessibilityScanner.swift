import AppKit
import ApplicationServices
import Darwin
import Foundation

final class AccessibilityScanner {
    private let maxDepth = 18
    private let maxElements = 3_000
    private let maxTextLength = 180

    var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    func requestTrustPrompt() {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func snapshot(for target: AIApp) -> AccessibilitySnapshot {
        guard let runningApp = findRunningApplication(for: target) else {
            return AccessibilitySnapshot(
                appIsRunning: false,
                isAccessible: isTrusted,
                processIdentifier: nil,
                probes: []
            )
        }

        guard isTrusted else {
            return AccessibilitySnapshot(
                appIsRunning: true,
                isAccessible: false,
                processIdentifier: runningApp.processIdentifier,
                probes: []
            )
        }

        let root = AXUIElementCreateApplication(runningApp.processIdentifier)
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
        var probes: [UIProbe] = []

        // Claude can expose thousands of sidebar nodes before the active chat.
        // Traverse the focused composer's small control group first, then sample
        // likely composer coordinates. Neither consumes the main tree's budget.
        scanFocusedComposer(root, probes: &probes)
        var anchorVisited = 0
        scanHitTestAnchors(root, visited: &anchorVisited, probes: &probes)

        var visited = 0
        walk(
            root,
            depth: 0,
            visited: &visited,
            probes: &probes,
            prioritizeTrailingChildren: target == .claude
        )

        // Chromium's accessible web content can live in a renderer helper
        // instead of the Electron browser process. Scan direct helpers too.
        for childPID in childProcessIdentifiers(of: runningApp.processIdentifier) {
            guard visited < maxElements else { break }
            let childRoot = AXUIElementCreateApplication(childPID)
            walk(
                childRoot,
                depth: 0,
                visited: &visited,
                probes: &probes,
                prioritizeTrailingChildren: target == .claude
            )
        }

        return AccessibilitySnapshot(
            appIsRunning: true,
            isAccessible: true,
            processIdentifier: runningApp.processIdentifier,
            probes: probes
        )
    }

    private func scanFocusedComposer(
        _ application: AXUIElement,
        probes: inout [UIProbe]
    ) {
        guard var neighborhood = elementAttribute(application, kAXFocusedUIElementAttribute) else {
            return
        }

        // In Claude's Chromium tree the composer controls are normally siblings
        // under the focused text area's grandparent.
        for _ in 0..<2 {
            guard let parent = elementAttribute(neighborhood, kAXParentAttribute) else { break }
            neighborhood = parent
        }

        var focusedVisited = 0
        walk(neighborhood, depth: 0, visited: &focusedVisited, probes: &probes)
    }

    private func findRunningApplication(for target: AIApp) -> NSRunningApplication? {
        let runningApplications = NSWorkspace.shared.runningApplications

        if let exactMatch = runningApplications.first(where: { app in
            let name = app.localizedName?.lowercased() ?? ""
            return target.processNames.contains(where: { name == $0.lowercased() })
        }) {
            return exactMatch
        }

        return runningApplications.first { app in
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            return app.activationPolicy == .regular && target.bundleHints.contains { hint in
                bundle.contains(hint.lowercased())
            }
        }
    }

    private func childProcessIdentifiers(of parentPID: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 128)
        let byteCount = buffer.withUnsafeMutableBytes { rawBuffer in
            proc_listchildpids(parentPID, rawBuffer.baseAddress, Int32(rawBuffer.count))
        }
        guard byteCount > 0 else { return [] }
        let count = min(Int(byteCount) / MemoryLayout<pid_t>.size, buffer.count)
        return Array(buffer.prefix(count)).filter { $0 > 0 }
    }

    private func scanHitTestAnchors(
        _ application: AXUIElement,
        visited: inout Int,
        probes: inout [UIProbe]
    ) {
        guard let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] else {
            return
        }

        let xFractions: [CGFloat] = [0.15, 0.35, 0.5, 0.7, 0.78, 0.85]
        let yFractions: [CGFloat] = [0.15, 0.35, 0.45, 0.5, 0.75, 0.9, 0.95]
        for window in windows.prefix(3) {
            guard let origin = pointAttribute(window, kAXPositionAttribute),
                  let size = sizeAttribute(window, kAXSizeAttribute),
                  size.width > 0,
                  size.height > 0 else {
                continue
            }

            for xFraction in xFractions {
                for yFraction in yFractions {
                    guard visited < maxElements else { return }
                    let x = origin.x + size.width * xFraction
                    let y = origin.y + size.height * yFraction
                    var hitElement: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(
                        application,
                        Float(x),
                        Float(y),
                        &hitElement
                    ) == .success,
                    let hitElement else {
                        continue
                    }

                    var current: AXUIElement? = hitElement
                    for _ in 0..<14 {
                        guard let element = current else { break }
                        let role = stringAttribute(element, kAXRoleAttribute) ?? ""
                        let text = compactText(for: element, role: role)
                        if !text.isEmpty {
                            probes.append(UIProbe(
                                role: role,
                                text: text,
                                enabled: boolAttribute(element, kAXEnabledAttribute)
                            ))
                        }
                        visited += 1
                        if visited >= maxElements { return }
                        current = elementAttribute(element, kAXParentAttribute)
                    }
                }
            }
        }
    }

    private func pointAttribute(_ element: AXUIElement, _ name: String) -> CGPoint? {
        guard let rawValue = attribute(element, name),
              CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }
        let value = unsafeBitCast(rawValue, to: AXValue.self)
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let rawValue = attribute(element, name),
              CFGetTypeID(rawValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(rawValue, to: AXUIElement.self)
    }

    private func sizeAttribute(_ element: AXUIElement, _ name: String) -> CGSize? {
        guard let rawValue = attribute(element, name),
              CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            return nil
        }
        let value = unsafeBitCast(rawValue, to: AXValue.self)
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    private func walk(
        _ element: AXUIElement,
        depth: Int,
        visited: inout Int,
        probes: inout [UIProbe],
        prioritizeTrailingChildren: Bool = false
    ) {
        guard depth <= maxDepth, visited < maxElements else { return }
        visited += 1

        let role = stringAttribute(element, kAXRoleAttribute) ?? ""
        let enabled = boolAttribute(element, kAXEnabledAttribute)
        let text = compactText(for: element, role: role)

        if !text.isEmpty {
            probes.append(UIProbe(role: role, text: text, enabled: enabled))
        }

        guard let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else {
            return
        }

        let orderedChildren = prioritizeTrailingChildren
            ? Array(children.reversed())
            : children

        for child in orderedChildren {
            walk(
                child,
                depth: depth + 1,
                visited: &visited,
                probes: &probes,
                prioritizeTrailingChildren: prioritizeTrailingChildren
            )
            if visited >= maxElements { break }
        }
    }

    private func compactText(for element: AXUIElement, role: String) -> String {
        var values: [String] = []
        let attributes: [String] = [
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXHelpAttribute,
            kAXIdentifierAttribute,
            kAXRoleDescriptionAttribute
        ]

        for attributeName in attributes {
            if let value = stringAttribute(element, attributeName), value.count <= maxTextLength {
                values.append(value)
            }
        }

        let shouldReadValue = role.localizedCaseInsensitiveContains("button")
            || role.localizedCaseInsensitiveContains("statictext")
            || role.localizedCaseInsensitiveContains("group")

        if shouldReadValue,
           let value = stringAttribute(element, kAXValueAttribute),
           value.count <= maxTextLength {
            values.append(value)
        }

        return Array(Set(values))
            .sorted()
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard result == .success else { return nil }
        return value
    }

    private func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    private func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        if let number = attribute(element, name) as? NSNumber {
            return number.boolValue
        }
        return nil
    }
}
