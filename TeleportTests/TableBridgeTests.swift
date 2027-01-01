import AppKit
import XCTest
@testable import Teleport

/// The bridge needs to be its table's target to hear double clicks, but that
/// target also gets SwiftUI's own single-click action.
@MainActor
final class TableBridgeTests: XCTestCase {

    private final class ListOwner: NSObject {
        var clicks = 0
        @objc func rowClicked(_ sender: Any?) { clicks += 1 }
    }

    func test_bridgedTable_stillSendsItsOwnClickAction_toItsOwnTarget() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let table = NSTableView(frame: content.bounds)
        let owner = ListOwner()
        table.target = owner
        table.action = #selector(ListOwner.rowClicked(_:))
        let anchor = NSView(frame: content.bounds)
        content.addSubview(anchor)
        content.addSubview(table)

        let bridge = TableBridge.Coordinator(handle: nil, onConnect: nil, onDoubleClick: { _ in })
        bridge.anchor = anchor
        bridge.connectIfNeeded()
        XCTAssertNotNil(table.doubleAction)

        let target = try XCTUnwrap(table.target as? NSObject)
        XCTAssertTrue(target.responds(to: table.action))
        guard target.responds(to: table.action) else { return }   // it would raise
        table.sendAction(table.action, to: table.target)
        XCTAssertEqual(owner.clicks, 1)

        // A bridge that replaces this one still reaches the list's own target.
        let second = TableBridge.Coordinator(handle: nil, onConnect: nil, onDoubleClick: { _ in })
        second.anchor = anchor
        second.connectIfNeeded()
        table.sendAction(table.action, to: table.target)
        XCTAssertEqual(owner.clicks, 2)
    }
}
