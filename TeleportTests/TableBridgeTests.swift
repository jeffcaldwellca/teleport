import XCTest
@testable import Teleport

@MainActor
final class TableBridgeTests: XCTestCase {

    private final class TableTarget: NSObject {
        var clicks = 0
        @objc func onAction(_ sender: Any?) { clicks += 1 }
    }

    /// A table in a window with a bridge's host view on top of it, as in a pane.
    private func makeTable(target: TableTarget) -> (window: NSWindow, table: NSTableView, anchor: NSView) {
        let frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        let window = NSWindow(contentRect: frame, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let table = NSTableView(frame: frame)
        table.target = target
        table.action = #selector(TableTarget.onAction)
        let anchor = NSView(frame: frame)
        window.contentView?.addSubview(table)
        window.contentView?.addSubview(anchor)
        return (window, table, anchor)
    }

    private func connect(_ anchor: NSView) -> TableBridge.Coordinator {
        let bridge = TableBridge.Coordinator(handle: nil, onConnect: nil, onDoubleClick: { _ in })
        bridge.anchor = anchor
        bridge.connectIfNeeded()
        return bridge
    }

    /// The table has one target for both its actions. The bridge takes it for
    /// the double click; the single click has to go on to SwiftUI, or every
    /// click in the sidebar raises an exception.
    func test_singleClickAction_stillReachesTheTablesOwnTarget() {
        let target = TableTarget()
        let (window, table, anchor) = makeTable(target: target)
        let bridge = connect(anchor)

        XCTAssertTrue(table.target === bridge)
        XCTAssertTrue(table.sendAction(table.action, to: table.target))
        XCTAssertEqual(target.clicks, 1)
        withExtendedLifetime(window) {}
    }

    func test_aSecondBridge_doesNotDependOnTheFirst() {
        let target = TableTarget()
        let (window, table, anchor) = makeTable(target: target)
        var first: TableBridge.Coordinator? = connect(anchor)
        XCTAssertNotNil(first)
        let second = connect(anchor)
        first = nil

        XCTAssertTrue(table.target === second)
        XCTAssertTrue(table.sendAction(table.action, to: table.target))
        XCTAssertEqual(target.clicks, 1)
        withExtendedLifetime(window) {}
    }
}
