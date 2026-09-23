import Foundation

enum ActivityTransition {
    static func shouldShowCompletion(
        from previous: ActivityState?,
        to current: ActivityState
    ) -> Bool {
        guard current == .idle else { return false }
        return previous == .generating || previous == .needsAttention
    }
}
