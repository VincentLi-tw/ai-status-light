import AppKit
import ApplicationServices
import Darwin
import Foundation

func childProcessIdentifiers(of parentPID: pid_t) -> [pid_t] {
    var buffer = [pid_t](repeating: 0, count: 128)
    let byteCount = buffer.withUnsafeMutableBytes { rawBuffer in
        proc_listchildpids(parentPID, rawBuffer.baseAddress, Int32(rawBuffer.count))
    }
    guard byteCount > 0 else { return [] }
    let count = min(Int(byteCount) / MemoryLayout<pid_t>.size, buffer.count)
    return Array(buffer.prefix(count)).filter { $0 > 0 }
}

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    guard result == .success else { return nil }
    return value
}

func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
    attribute(element, name) as? String
}

func compactText(for element: AXUIElement, role: String) -> String {
    var values: [String] = []
    for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute, kAXRoleDescriptionAttribute] {
        if let value = stringAttribute(element, name), value.count <= 200 {
            values.append(value)
        }
    }
    if role.localizedCaseInsensitiveContains("button")
        || role.localizedCaseInsensitiveContains("statictext")
        || role.localizedCaseInsensitiveContains("group")
        || role.localizedCaseInsensitiveContains("progress") {
        if let value = stringAttribute(element, kAXValueAttribute), value.count <= 200 {
            values.append(value)
        }
    }
    return Array(Set(values)).sorted().joined(separator: " | ")
}

func walk(_ element: AXUIElement, depth: Int, visited: inout Int, keywords: [String], out: inout [String]) {
    guard depth <= 22, visited < 8000 else { return }
    visited += 1

    let role = stringAttribute(element, kAXRoleAttribute) ?? ""
    let text = compactText(for: element, role: role)
    if !text.isEmpty {
        let lower = text.lowercased()
        if keywords.contains(where: { lower.contains($0.lowercased()) }) {
            out.append("depth=\(depth) role=\(role) text=\(text)")
        }
    }

    guard let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return }
    for child in children {
        walk(child, depth: depth + 1, visited: &visited, keywords: keywords, out: &out)
        if visited >= 8000 { break }
    }
}

guard AXIsProcessTrusted() else {
    print("NOT_TRUSTED - grant Accessibility permission to this exact binary path, then re-run:")
    print(CommandLine.arguments[0])
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
    exit(1)
}

let targetName = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Claude"

guard let target = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == targetName }) else {
    print("\(targetName).app not running")
    exit(1)
}

let root = AXUIElementCreateApplication(target.processIdentifier)
_ = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, true as CFTypeRef)
_ = AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, true as CFTypeRef)

let keywords = [
    "%", "hour", "week", "reset", "limit", "used", "usage", "quota", "remaining",
    "message", "plan", "小時", "週", "重置", "用量", "已使用", "剩餘", "額度", "訊息"
]
var visited = 0
var out: [String] = []
walk(root, depth: 0, visited: &visited, keywords: keywords, out: &out)

for childPID in childProcessIdentifiers(of: target.processIdentifier) {
    guard visited < 8000 else { break }
    let childRoot = AXUIElementCreateApplication(childPID)
    walk(childRoot, depth: 0, visited: &visited, keywords: keywords, out: &out)
}

print("probeCount=\(visited) matches=\(out.count)")
for line in out {
    print(line)
}
