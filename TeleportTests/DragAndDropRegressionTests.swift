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
        let window = try await show(list, rows: rows, in: AppState(), line: line)
        defer { window.close() }
        XCTAssertEqual(try XCTUnwrap(window.contentView.flatMap(Self.tableView(in:))).registeredDraggedTypes, [], line: line)
    }

    /// Puts `list` in a window and waits for its rows.
    private func show(_ list: FileListView, rows: Int, in state: AppState, line: UInt = #line) async throws -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: list.environment(state))
        window.orderBack(nil)
        for _ in 0..<100 {
            if window.contentView.flatMap(Self.tableView(in:))?.numberOfRows == rows { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(window.contentView.flatMap(Self.tableView(in:))?.numberOfRows, rows, line: line)
        // The bridge finds its table on a later turn of the run loop.
        try await Task.sleep(for: .milliseconds(100))
        return window
    }

    // MARK: - Drops

    private func localFolder() async throws -> (url: URL, browser: BrowserViewModel) {
        let url = FileManager.default.temporaryDirectory.appending(component: "drops-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appending(component: "docs"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: url.appending(component: "a.txt"))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let browser = BrowserViewModel(localPath: url.path)
        await browser.loadDirectory(path: url.path)
        return (url, browser)
    }

    private func connectedState(_ client: ListingClient) async throws -> (AppState, RemoteSession) {
        let suite = "teleport-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let state = AppState(
            connectionStore: ConnectionStore(defaults: UserDefaults(suiteName: suite)!, secrets: MemorySecrets(), forgetPassphrase: { _ in }),
            removeKeyBookmark: { _ in }, clientFactory: { _, _ in client }
        )
        state.transferQueue = TransferQueueViewModel(passwordProvider: { _ in "" }, clientFactory: { _, _ in client })
        await state.openNewSession(for: Connection(host: "example.test", username: "alice", connectionProtocol: .sftp))
        return (state, try XCTUnwrap(state.activeSession))
    }

    /// Server items as a drag from the server pane leaves them on the
    /// pasteboard: the in-app reference, and a promise of the file itself.
    private func putOnDragPasteboard(_ names: [String], of session: RemoteSession, promise: PromisedFile) throws {
        let pasteboard = NSPasteboard(name: .drag)
        pasteboard.clearContents()
        pasteboard.writeObjects(try names.map { name in
            let item = NSPasteboardItem()
            let ref = RemoteFileRef(remotePath: "/\(name)", fileName: name, isDirectory: false, sessionID: session.id)
            item.setData(try JSONEncoder().encode(ref), forType: .init("com.teleport.remote-item"))
            item.setDataProvider(promise, forTypes: [.init("public.data"), .fileURL])
            return item
        })
    }

    private let serverItems = [
        FileItem(name: "docs", path: "/docs", isDirectory: true),
        FileItem(name: "a.txt", path: "/a.txt", isDirectory: false),
        FileItem(name: "b.txt", path: "/b.txt", isDirectory: false),
    ]

    /// The promised file can only be downloaded with the main actor's help.
    /// Asking for it while handling the drop (which macOS 27 does inside
    /// `DropInfo.itemProviders(for:)`) blocks the main thread for good.
    func test_serverItemsDroppedOnTheLocalPane_areAllQueued_withoutAskingForThePromisedFiles() async throws {
        let (state, session) = try await connectedState(ListingClient(items: serverItems))
        let local = try await localFolder()
        let window = try await show(FileListView(vm: local.browser, side: .local, remoteSession: nil), rows: 2, in: state)
        defer { window.close() }
        let promise = PromisedFile()
        try putOnDragPasteboard(["a.txt", "b.txt"], of: session, promise: promise)

        let drag = try FakeDrag(over: window)
        let over0 = try await drag.move(toRow: 0)
        XCTAssertEqual(over0, .copy)
        XCTAssertTrue(drag.drop())
        try await waitUntil("both downloads to be queued") { state.transferQueue.tasks.count == 2 }

        XCTAssertEqual(Set(state.transferQueue.tasks.map(\.remotePath)), ["/a.txt", "/b.txt"])
        XCTAssertEqual(Set(state.transferQueue.tasks.map { $0.localURL.deletingLastPathComponent().lastPathComponent }), ["docs"])
        XCTAssertEqual(promise.requests, 0)
    }

    /// A drag within a pane starts over its own row, where it can't land;
    /// saying so there must not rule out the folder it is on its way to.
    func test_serverItemsDraggedWithinThePane_canLandOnAFolder_afterCrossingRowsTheyCant() async throws {
        let client = ListingClient(items: serverItems)
        let (state, session) = try await connectedState(client)
        let window = try await show(FileListView(vm: session.browser, side: .remote, remoteSession: session), rows: 3, in: state)
        defer { window.close() }
        try putOnDragPasteboard(["a.txt", "b.txt"], of: session, promise: PromisedFile())

        let drag = try FakeDrag(over: window)
        let over1 = try await drag.move(toRow: 1)
        XCTAssertEqual(over1, [])
        let over0 = try await drag.move(toRow: 0)
        XCTAssertEqual(over0, .copy)
        XCTAssertTrue(drag.drop())
        try await waitUntil("both moves") { client.renames.count == 2 }
        XCTAssertEqual(client.renames, ["/a.txt > /docs/a.txt", "/b.txt > /docs/b.txt"])
    }

    func test_filesFromFinder_droppedOnTheServerPane_areAllUploaded() async throws {
        let (state, session) = try await connectedState(ListingClient(items: serverItems))
        let local = try await localFolder()
        try Data("c".utf8).write(to: local.url.appending(component: "c.txt"))
        let window = try await show(FileListView(vm: session.browser, side: .remote, remoteSession: session), rows: 3, in: state)
        defer { window.close() }
        let pasteboard = NSPasteboard(name: .drag)
        pasteboard.clearContents()
        pasteboard.writeObjects(["a.txt", "c.txt"].map { local.url.appending(component: $0) as NSURL })

        let drag = try FakeDrag(over: window)
        let over0 = try await drag.move(toRow: 0)
        XCTAssertEqual(over0, .copy)
        XCTAssertTrue(drag.drop())
        try await waitUntil("both uploads to be queued") { state.transferQueue.tasks.count == 2 }
        XCTAssertEqual(Set(state.transferQueue.tasks.map(\.remotePath)), ["/docs/a.txt", "/docs/c.txt"])
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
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
    private let lock = NSLock()
    private var _renames: [String] = []
    var renames: [String] { lock.withLock { _renames } }
    init(items: [FileItem]) { self.items = items }

    func listDirectory(at absolutePath: String) async throws -> [FileItem] { items }
    func connect() async throws {}
    func disconnect() async {}
    func createDirectory(at absolutePath: String) async throws {}
    func rename(from: String, to: String) async throws { lock.withLock { _renames.append("\(from) > \(to)") } }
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

/// The file promised by a server item on the pasteboard; counts who asks.
private final class PromisedFile: NSObject, NSPasteboardItemDataProvider {
    private(set) var requests = 0
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        requests += 1
    }
}

/// A drag of whatever is on the drag pasteboard, steered by hand over the
/// pane's drop area the way AppKit would.
@MainActor
private final class FakeDrag: NSObject, NSDraggingInfo {
    private let window: NSWindow
    private let table: NSTableView
    private let area: NSView
    private var entered = false
    private(set) var draggingLocation = NSPoint.zero

    init(over window: NSWindow) throws {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let views = all(try XCTUnwrap(window.contentView))
        self.window = window
        table = try XCTUnwrap(views.lazy.compactMap { $0 as? NSTableView }.first)
        area = try XCTUnwrap(views.first { !$0.registeredDraggedTypes.isEmpty && !($0 is NSTableView) })
    }

    /// AppKit repeats its updates while the pointer rests, and SwiftUI answers
    /// some of them from the one before.
    func move(toRow row: Int) async throws -> NSDragOperation {
        let rect = table.rect(ofRow: row)
        draggingLocation = table.convert(NSPoint(x: rect.minX + 40, y: rect.midY), to: nil)
        defer { entered = true }
        if !entered { _ = area.draggingEntered(self) }
        for _ in 0..<5 {
            _ = area.draggingUpdated(self)
            try await Task.sleep(for: .milliseconds(50))
        }
        return area.draggingUpdated(self)
    }

    func drop() -> Bool { area.prepareForDragOperation(self) && area.performDragOperation(self) }

    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: .drag) }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
