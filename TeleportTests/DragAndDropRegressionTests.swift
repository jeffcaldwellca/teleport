import AppKit
import SwiftUI
import TeleportKit
import XCTest
@testable import Teleport

/// Drag and drop faults that took the whole app down.
@MainActor
final class DragAndDropRegressionTests: XCTestCase {

    /// A SwiftUI `Table` with a `dropDestination` on any row registers its
    /// backing table for drops, and on macOS 27 AppKit's question "may this
    /// land here?" then crashes inside SwiftUI (GitHub issue #5). Drops belong
    /// to the pane (`PaneDropDelegate`); the table itself must stay out of it.
    func test_fileListTable_doesNotHandleDropsItself() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: "drops-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(component: "docs"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appending(component: "a.txt"))
        defer { try? FileManager.default.removeItem(at: folder) }

        let local = BrowserViewModel(localPath: folder.path)
        await local.loadDirectory(path: folder.path)
        try await assertTableTakesNoDrops(FileListView(vm: local, side: .local, remoteSession: nil), rows: 2)

        let client = ListingClient(items: [
            FileItem(name: "docs", path: "/docs", isDirectory: true),
            FileItem(name: "a.txt", path: "/a.txt", isDirectory: false),
        ])
        let session = RemoteSession(connection: Connection(host: "example.test", username: "alice", connectionProtocol: .sftp), client: client)
        await session.browser.loadDirectory(path: "/")
        try await assertTableTakesNoDrops(FileListView(vm: session.browser, side: .remote, remoteSession: session), rows: 2)
    }

    private func assertTableTakesNoDrops(_ list: FileListView, rows: Int, line: UInt = #line) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: list.environment(AppState()))
        window.orderBack(nil)
        defer { window.close() }

        var table: NSTableView?
        for _ in 0..<100 {
            table = window.contentView.flatMap(Self.tableView(in:))
            if table?.numberOfRows == rows { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let found = try XCTUnwrap(table, line: line)
        XCTAssertEqual(found.numberOfRows, rows, line: line)
        XCTAssertEqual(found.registeredDraggedTypes, [], line: line)
    }

    private static func tableView(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap(tableView(in:)).first
    }

    /// Items have to be asked for together: here, as in a real drop, the
    /// first is only delivered once the last has been asked for.
    func test_dropPayloads_asksForEveryItemAtOnce_andKeepsTheirOrder() async {
        var pending: [() -> Void] = []
        let payloads = DropPayloads<String>([NSItemProvider(), NSItemProvider(), NSItemProvider()]) { _, done in
            let index = pending.count
            pending.append { done(index == 1 ? nil : "item \(index)") }
        }
        XCTAssertEqual(pending.count, 3)

        pending.reversed().forEach { $0() }
        let values = await payloads.values()
        XCTAssertEqual(values, ["item 0", "item 2"])
    }

    /// On quit macOS collects everything still promised on the pasteboard. A
    /// dragged server item is a promise only the main actor can keep, and the
    /// main actor is what's waiting, so the quit hung (GitHub issue #7).
    func test_quitting_withdrawsWhatALastDragPromised() {
        let pasteboard = NSPasteboard(name: .drag)
        pasteboard.clearContents()
        pasteboard.setString("left over from a drag", forType: .string)

        XCTAssertEqual(AppDelegate().applicationShouldTerminate(NSApplication.shared), .terminateNow)

        XCTAssertNil(pasteboard.string(forType: .string))
    }
}

/// A server with one fixed folder listing.
private final class ListingClient: RemoteClient, @unchecked Sendable {
    private let items: [FileItem]
    init(items: [FileItem]) { self.items = items }

    func listDirectory(at absolutePath: String) async throws -> [FileItem] { items }
    func connect() async throws {}
    func disconnect() async {}
    func createDirectory(at absolutePath: String) async throws {}
    func rename(from: String, to: String) async throws {}
    func download(remotePath: String, to localURL: URL, resume: Bool,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {}
    func upload(from localURL: URL, remotePath: String, resume: Bool,
                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {}
    func keepAlive() async {}
    func ping() async throws {}
    func delete(at absolutePath: String, isDirectory: Bool) async throws {}
    func setPermissions(_ octal: Int, at absolutePath: String) async throws {}
    func setOwnership(owner: String, group: String, at absolutePath: String) async throws {}
    func remoteModifiedDate(at remotePath: String) async -> Date? { nil }
    func setModifiedDate(_ date: Date, at remotePath: String) async {}
    func fileExists(at remotePath: String) async -> Bool { false }
}
