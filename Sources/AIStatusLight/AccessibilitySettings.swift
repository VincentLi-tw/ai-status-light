import Foundation

/// Accessibility scanning is opt-in: without it the app never touches the AX
/// API and never asks for the permission.
struct AccessibilitySettings {
    static let enabledKey = "accessibilityScanEnabled"

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }
}
