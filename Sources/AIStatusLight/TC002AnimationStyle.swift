import Foundation

/// Which artwork the TC002 and its preview panel use.
enum TC002AnimationStyle: String, CaseIterable {
    /// Status dots and status GIFs only.
    case normal
    /// The GPT knot and the Claw mascot.
    case mascot

    var title: String {
        switch self {
        case .normal: return "普通"
        case .mascot: return "吉祥物"
        }
    }
}

struct TC002AnimationSettings {
    static let styleKey = "tc002AnimationStyle"

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var style: TC002AnimationStyle {
        get {
            defaults.string(forKey: Self.styleKey).flatMap(TC002AnimationStyle.init(rawValue:)) ?? .normal
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.styleKey) }
    }
}
