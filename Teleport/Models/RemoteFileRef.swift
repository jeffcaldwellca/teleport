import AppKit
import CoreTransferable
import UniformTypeIdentifiers

extension UTType {
    /// Internal drag payload identifying a remote file/folder. Lets a drag from
    /// the remote pane be dropped on the local pane and routed through the
    /// transfer queue (progress, conflicts, retries) instead of the ad-hoc
    /// temp-file export used for drags out to Finder.
    static let teleportRemoteItem = UTType(exportedAs: "com.teleport.remote-item")
}

/// Codable stand-in for a remote item used in pane-to-pane drags. Carries no
/// client — only the id of the session it was dragged from, which the drop
/// target looks up among the open sessions. A stale drag can't smuggle a dead
/// connection, and a drop can't land on a different server than its source.
struct RemoteFileRef: Codable, Transferable {
    let remotePath: String
    let fileName: String
    let isDirectory: Bool
    var sessionID: UUID? = nil

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .teleportRemoteItem)
    }

    /// Whether a drag lists this payload after the real file rather than before.
    ///
    /// From macOS 27 Finder takes the first representation of a drag, whatever
    /// it is: with the payload first, it saves that as a file called "Teleport
    /// Remote Item". The panes find the payload wherever it is in the list
    /// there (see `items(on:)`).
    static let isExportedLast: Bool = {
        if #available(macOS 27, *) { return true }
        return false
    }()

    /// The remote items on `pasteboard`, in the order they were dragged.
    ///
    /// Asks for the in-app payload and nothing else. A drag also promises the
    /// real files, and those must not be asked for here: the main thread would
    /// wait for a download that needs the main thread to run.
    static func items(on pasteboard: NSPasteboard) -> [RemoteFileRef] {
        let type = NSPasteboard.PasteboardType(UTType.teleportRemoteItem.identifier)
        return (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.data(forType: type).flatMap { try? JSONDecoder().decode(RemoteFileRef.self, from: $0) }
        }
    }
}
