import AppKit

@MainActor
enum PanelWindowPolicy {
    static func apply(to window: NSWindow?, pinned: Bool, locked: Bool) {
        guard let window else { return }
        window.level = pinned ? .floating : .normal
        // Pinning is a local z-order preference, not permission to overlay
        // another application's native full-screen Space or follow all Spaces.
        window.collectionBehavior = [.managed, .fullScreenNone]
        window.isMovableByWindowBackground = !locked
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        if let panel = window as? NSPanel {
            panel.isFloatingPanel = pinned
            panel.hidesOnDeactivate = false
        }
    }
}
