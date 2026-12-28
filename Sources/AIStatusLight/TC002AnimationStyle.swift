import Foundation

/// Which artwork the TC002 and its preview panel use.
enum TC002AnimationStyle: String, CaseIterable {
    /// Status dots and status GIFs only.
    case normal
    /// The GPT knot and the Claw mascot.
    case mascot
    /// One row per service: a status lamp and long usage bars.
    case meter
    /// A large status symbol per service.
    case icon

    var title: String {
        switch self {
        case .normal: return "普通"
        case .mascot: return "吉祥物"
        case .meter: return "儀表"
        case .icon: return "圖示"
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
