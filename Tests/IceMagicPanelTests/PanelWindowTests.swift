import XCTest
import AppKit
import SwiftUI
@testable import IceMagicPanel

@MainActor
final class PanelWindowTests: XCTestCase {
    func testPinUnpinRestoresLevelAndInputWithoutShowingWindow() {
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 250, height: 168),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        for _ in 0..<5 {
            panel.ignoresMouseEvents = true
            PanelWindowPolicy.apply(to: panel, pinned: true, locked: true)
            XCTAssertEqual(panel.level, .floating)
            XCTAssertFalse(panel.collectionBehavior.contains(.fullScreenAuxiliary))
            XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
            XCTAssertTrue(panel.isFloatingPanel)
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertFalse(panel.isMovableByWindowBackground)
            PanelWindowPolicy.apply(to: panel, pinned: false, locked: false)
            XCTAssertEqual(panel.level, .normal)
            XCTAssertEqual(panel.collectionBehavior, [.managed, .fullScreenNone])
            XCTAssertFalse(panel.isFloatingPanel)
            XCTAssertFalse(panel.hidesOnDeactivate)
            XCTAssertTrue(panel.isMovableByWindowBackground)
            XCTAssertTrue(panel.acceptsMouseMovedEvents)
        }
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.isVisible)
    }

    func testHostingViewAcceptsFirstClickFromInactiveApplication() {
        let host = PanelHostingView(rootView: Text("fixture"))
        XCTAssertTrue(host.acceptsFirstMouse(for: nil))
    }
}
