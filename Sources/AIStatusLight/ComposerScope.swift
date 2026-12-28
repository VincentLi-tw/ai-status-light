import Foundation

/// A node of an accessibility tree. Properties are read on demand because each
/// one is an inter-process call on a real element.
protocol UINode {
    var role: String { get }
    var text: String { get }
    var enabled: Bool? { get }
    var childNodes: [Self] { get }
}

/// Finds the message composer and reads only the controls around it, so that
/// sidebar titles, the transcript and the draft never reach the classifier.
///
/// The composer's position is cached as a child-index path. Each call re-reads
/// the controls there; the full tree is searched again only when the path no
/// longer leads to a text input.
final class ComposerScope<Node: UINode> {
    private struct Location {
        let window: Int
        /// Child indexes from the window down to the input.
        let path: [Int]
        /// How many of those steps lead to the subtree that gets collected.
        let scopeDepth: Int
        let inputRole: String
    }

    private let retryInterval: TimeInterval = 5
    private let maxSearchNodes = 12_000
    private let maxSearchDepth = 120
    /// Wrapper groups between the input and its toolbar.
    private let maxClimbToButtons = 10
    /// A permission card is small; a sibling larger than this is transcript.
    private let maxOuterSiblingNodes = 80
    private let maxCollectedNodes = 400

    private var location: Location?
    private var lastFailedSearch: Date?

    init() {}

    func probes(windows: [Node], now: Date) -> [UIProbe] {
        if let cached = location {
            if let chain = resolve(cached, in: windows) {
                return collect(chain, at: cached)
            }
            location = nil
        } else if let lastFailedSearch,
                  now.timeIntervalSince(lastFailedSearch) < retryInterval {
            return []
        }

        guard let found = search(windows),
              let chain = resolve(found, in: windows) else {
            lastFailedSearch = now
            return []
        }
        lastFailedSearch = nil
        location = found
        return collect(chain, at: found)
    }

    /// Nodes from the window to the input, or nil if the path went stale.
    private func resolve(_ location: Location, in windows: [Node]) -> [Node]? {
        guard windows.indices.contains(location.window) else { return nil }
        var chain = [windows[location.window]]
        for index in location.path {
            let children = chain[chain.count - 1].childNodes
            guard children.indices.contains(index) else { return nil }
            chain.append(children[index])
        }
        return chain.last?.role == location.inputRole ? chain : nil
    }

    private func search(_ windows: [Node]) -> Location? {
        var budget = maxSearchNodes
        var fallback: (window: Int, path: [Int])?

        // Depth first, last child first: the composer sits at the bottom of the
        // page, after the potentially huge sidebar and transcript.
        func visit(_ node: Node, window: Int, path: [Int]) -> (window: Int, path: [Int])? {
            guard budget > 0, path.count <= maxSearchDepth else { return nil }
            budget -= 1
            let role = node.role
            if role == "AXTextArea" { return (window, path) }
            if role == "AXTextField" {
                if fallback == nil, !isSearchField(node) { fallback = (window, path) }
                return nil
            }
            for (index, child) in node.childNodes.enumerated().reversed() {
                if let found = visit(child, window: window, path: path + [index]) {
                    return found
                }
            }
            return nil
        }

        var textArea: (window: Int, path: [Int])?
        for (index, window) in windows.enumerated() where textArea == nil {
            textArea = visit(window, window: index, path: [])
        }
        guard let input = textArea ?? fallback else { return nil }

        var chain = [windows[input.window]]
        for index in input.path {
            chain.append(chain[chain.count - 1].childNodes[index])
        }
        return Location(
            window: input.window,
            path: input.path,
            scopeDepth: scopeDepth(for: chain),
            inputRole: chain[chain.count - 1].role
        )
    }

    /// One level above the closest ancestor that holds a button: the composer
    /// box, plus whatever is stacked on it (permission cards, error banners).
    private func scopeDepth(for chain: [Node]) -> Int {
        let inputDepth = chain.count - 1
        var climbed = 1
        while climbed < min(inputDepth, maxClimbToButtons), !containsButton(chain[inputDepth - climbed]) {
            climbed += 1
        }
        return max(0, inputDepth - climbed - 1)
    }

    private func containsButton(_ node: Node) -> Bool {
        var budget = maxOuterSiblingNodes
        func visit(_ node: Node) -> Bool {
            guard budget > 0 else { return false }
            budget -= 1
            let role = node.role
            if role.localizedCaseInsensitiveContains("button") { return true }
            if isOpaque(role) { return false }
            return node.childNodes.contains(where: visit)
        }
        return node.childNodes.contains(where: visit)
    }

    /// Conversation lists, scrolled content and text inputs are never read.
    private func isOpaque(_ role: String) -> Bool {
        ["AXList", "AXScrollArea", "AXTextArea", "AXTextField"].contains(role)
    }

    private func isSearchField(_ node: Node) -> Bool {
        let text = node.text
        return text.localizedCaseInsensitiveContains("search") || text.contains("搜尋")
    }

    private func collect(_ chain: [Node], at location: Location) -> [UIProbe] {
        let scopeDepth = location.scopeDepth
        let path = location.path
        var probes: [UIProbe] = []
        var budget = maxCollectedNodes

        func record(_ node: Node, role: String) {
            let text = node.text
            if !text.isEmpty {
                probes.append(UIProbe(role: role, text: text, enabled: node.enabled))
            }
        }

        func visit(_ node: Node) {
            guard budget > 0 else { return }
            budget -= 1
            let role = node.role
            guard !isOpaque(role) else { return }
            record(node, role: role)
            node.childNodes.forEach(visit)
        }

        // Walk down the chain to the input: ancestors are entered even when they
        // are scroll areas, but the input itself is never read.
        func visitAncestor(_ depth: Int) {
            guard depth < chain.count - 1 else { return }
            budget -= 1
            // Ancestors' own labels are skipped: a region can be named after
            // the conversation.
            let node = chain[depth]
            for (index, child) in node.childNodes.enumerated() {
                if index == path[depth] {
                    visitAncestor(depth + 1)
                } else if depth >= chain.count - 2 || isSmall(child) {
                    visit(child)
                }
            }
        }

        visitAncestor(scopeDepth)
        return probes
    }

    private func isSmall(_ node: Node) -> Bool {
        var budget = maxOuterSiblingNodes
        func visit(_ node: Node) -> Bool {
            budget -= 1
            guard budget >= 0 else { return false }
            if isOpaque(node.role) { return true }
            return node.childNodes.allSatisfy(visit)
        }
        return visit(node)
    }
}
