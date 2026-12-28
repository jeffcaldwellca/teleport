import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import Teleport

final class RemoteFileRefTests: XCTestCase {

    /// The payload names the session it was dragged from, so a drop is
    /// handled against that server — never whichever tab is on screen.
    func test_roundTripsTheSessionItCameFrom() throws {
        let session = UUID()
        let ref = RemoteFileRef(remotePath: "/var/www/a.txt", fileName: "a.txt", isDirectory: false, sessionID: session)

        let decoded = try JSONDecoder().decode(RemoteFileRef.self, from: JSONEncoder().encode(ref))

        XCTAssertEqual(decoded.sessionID, session)
        XCTAssertEqual(decoded.remotePath, "/var/www/a.txt")
    }

    func test_payloadWithoutASession_stillDecodes() throws {
        let json = Data(#"{"remotePath":"/a","fileName":"a","isDirectory":true}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteFileRef.self, from: json)
        XCTAssertNil(decoded.sessionID)
        XCTAssertTrue(decoded.isDirectory)
    }

    // MARK: Reading a drag

    /// Notes which types are asked for, and only ever has the in-app payload.
    private final class DragSource: NSObject, NSPasteboardItemDataProvider {
        let ref: RemoteFileRef
        private(set) var requested: [NSPasteboard.PasteboardType] = []
        init(_ ref: RemoteFileRef) { self.ref = ref }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                        provideDataForType type: NSPasteboard.PasteboardType) {
            requested.append(type)
            if type == RemoteFileRefTests.payload { item.setData(try! JSONEncoder().encode(ref), forType: type) }
        }
    }

    private static let payload = NSPasteboard.PasteboardType(UTType.teleportRemoteItem.identifier)

    private func pasteboard(with items: [NSPasteboardItem]) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        return pasteboard
    }

    /// Asking for a promised file blocks the main thread on a download that
    /// needs it, so reading a drop must leave the promises alone.
    @MainActor
    func test_itemsOnPasteboard_readsEveryItemInOrder_withoutAskingForItsFile() {
        let sources = [
            DragSource(RemoteFileRef(remotePath: "/photos", fileName: "photos", isDirectory: true)),
            DragSource(RemoteFileRef(remotePath: "/a.txt", fileName: "a.txt", isDirectory: false)),
        ]
        let board = pasteboard(with: sources.map { source in
            let item = NSPasteboardItem()
            item.setDataProvider(source, forTypes: [Self.payload, .fileURL])
            return item
        })

        let refs = RemoteFileRef.items(on: board)

        XCTAssertEqual(refs.map(\.remotePath), ["/photos", "/a.txt"])
        XCTAssertEqual(refs.map(\.isDirectory), [true, false])
        XCTAssertEqual(sources.map(\.requested), [[Self.payload], [Self.payload]])
    }

    @MainActor
    func test_itemsOnPasteboard_skipsWhatIsNotARemoteItem() {
        let file = NSPasteboardItem()
        file.setString("file:///tmp/a.txt", forType: .fileURL)
        let damaged = NSPasteboardItem()
        damaged.setData(Data("nope".utf8), forType: Self.payload)

        XCTAssertTrue(RemoteFileRef.items(on: pasteboard(with: [file, damaged])).isEmpty)
    }
}
