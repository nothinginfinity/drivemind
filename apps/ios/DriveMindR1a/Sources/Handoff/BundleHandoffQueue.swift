import Foundation

/// Actor-isolated queue so FoundationModels / Cloud Brain tools can enqueue
/// verified excerpts for the live Bundle Drawer without touching MainActor UI types.
actor BundleHandoffQueue {
    private var pending: [ApprovedExcerpt] = []

    func enqueue(_ excerpt: ApprovedExcerpt) {
        pending.removeAll { $0.relativePath == excerpt.relativePath }
        pending.append(excerpt)
    }

    func contains(relativePath: String) -> Bool {
        pending.contains { $0.relativePath == relativePath }
    }

    func drain() -> [ApprovedExcerpt] {
        defer { pending.removeAll() }
        return pending
    }

    func peekPaths() -> [String] {
        pending.map(\.relativePath)
    }
}
