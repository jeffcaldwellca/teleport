import Foundation
import CryptoKit
import NIOCore
import NIOSSH
import Citadel

/// Persistent record of trusted SSH host keys, keyed by `host:port`.
/// A `nil` `storeURL` means "in-memory only, never persisted" — useful for
/// tests and other short-lived, isolated trust decisions.
public actor SSHHostKeyStore {

    /// Recomputes the Application Support URL fresh on every persist, not just at
    /// `.shared`'s first access — so a transient failure to resolve/create the
    /// Application Support directory (disk full, container not yet mounted)
    /// self-heals on the next write instead of permanently disabling
    /// persistence for the rest of the process.
    public static let shared = SSHHostKeyStore(storeURLProvider: { appSupportURL(file: "known_hosts.json") })

    /// FTPS certificates the user chose to trust although the system doesn't
    /// (self-signed, private CA, …). Same `host:port` → fingerprint shape as
    /// SSH host keys, kept in a file of its own.
    public static let tlsCertificates = SSHHostKeyStore(
        storeURLProvider: { appSupportURL(file: "trusted_certificates.json") }
    )

    private struct Entry: Codable {
        var fingerprint: String   // "SHA256:<hex>"
        var firstSeen: Date
    }

    private struct File: Codable {
        var schemaVersion: Int = 1
        var entries: [String: Entry] = [:]
    }

    private let storeURLProvider: () -> URL?
    private var file: File?
    private var loaded = false

    public init(storeURL: URL?) {
        self.storeURLProvider = { storeURL }
    }

    private init(storeURLProvider: @escaping () -> URL?) {
        self.storeURLProvider = storeURLProvider
    }

    /// Returns the stored fingerprint for `host:port`, or `nil` if none.
    public func fingerprint(for host: String, port: Int) -> String? {
        ensureLoaded()
        return file?.entries[Self.key(host: host, port: port)]?.fingerprint
    }

    /// Records `fingerprint` as trusted for `host:port`. Overwrites any prior entry.
    public func record(host: String, port: Int, fingerprint: String) throws {
        try mutate { file in
            file.entries[Self.key(host: host, port: port)] = Entry(
                fingerprint: fingerprint, firstSeen: Date()
            )
        }
    }

    /// Forgets the stored entry for `host:port`, if any.
    public func forget(host: String, port: Int) throws {
        try mutate { file in
            file.entries.removeValue(forKey: Self.key(host: host, port: port))
        }
    }

    /// Forgets the entry identified by its `"host:port"` key.
    public func forget(id: String) throws {
        try mutate { file in
            file.entries.removeValue(forKey: id)
        }
    }

    /// Forgets every trusted host key.
    public func forgetAll() throws {
        try mutate { file in
            file.entries.removeAll()
        }
    }

    /// A trusted host, for display/management in Settings.
    public struct TrustedHost: Identifiable, Sendable {
        public let id: String          // "host:port"
        public let host: String
        public let port: Int
        public let fingerprint: String
        public let firstSeen: Date
    }

    /// All trusted host keys, sorted by host.
    public func trustedHosts() -> [TrustedHost] {
        ensureLoaded()
        let entries = file?.entries ?? [:]
        return entries.map { key, entry in
            // Split "host:port" on the last colon (hosts won't contain one).
            if let colon = key.lastIndex(of: ":"), let port = Int(key[key.index(after: colon)...]) {
                return TrustedHost(id: key, host: String(key[..<colon]), port: port,
                                   fingerprint: entry.fingerprint, firstSeen: entry.firstSeen)
            }
            return TrustedHost(id: key, host: key, port: 0,
                               fingerprint: entry.fingerprint, firstSeen: entry.firstSeen)
        }
        .sorted { ($0.host, $0.port) < ($1.host, $1.port) }
    }

    // MARK: - Storage

    private static func key(host: String, port: Int) -> String { "\(host):\(port)" }

    private static func appSupportURL(file: String) -> URL? {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let dir = support.appending(component: "Teleport")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(component: file)
    }

    private func decodeFile(at url: URL) -> File? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(File.self, from: data)
    }

    /// A store file that exists but can't be read as one (truncated, edited
    /// by hand, written by a newer version). Its entries are unknown, not
    /// absent: hosts in it will be asked about again, but it must never be
    /// written over, or every key pinned in it is lost for good.
    private func isUnreadable(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) && decodeFile(at: url) == nil
    }

    /// Moves an unreadable store file aside (next to it, timestamped) so the
    /// write that follows starts a new file instead of replacing it. Throws
    /// if it can't be moved, rather than writing over it.
    private func setAsideUnreadable(_ url: URL) throws {
        guard isUnreadable(url) else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let aside = url.deletingLastPathComponent()
            .appending(component: "\(url.lastPathComponent).unreadable-\(stamp)")
        try FileManager.default.moveItem(at: url, to: aside)
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let url = storeURLProvider() else { file = File(); return }
        file = decodeFile(at: url) ?? File()
    }

    /// Applies `change` to the freshest on-disk state (re-read right before
    /// writing, not the possibly-stale in-memory snapshot from an earlier
    /// `ensureLoaded()`) and persists the result. This narrows — though,
    /// without an OS-level file lock, doesn't fully eliminate — the
    /// lost-update window when multiple `tport` processes trust different
    /// new hosts concurrently against the same `known_hosts.json`.
    private func mutate(_ change: (inout File) -> Void) throws {
        var current: File
        if let url = storeURLProvider() {
            if isUnreadable(url) {
                try setAsideUnreadable(url)
                current = file ?? File()
            } else {
                current = decodeFile(at: url) ?? file ?? File()
            }
        } else {
            current = file ?? File()
        }
        change(&current)
        file = current
        loaded = true
        try persist()
    }

    private func persist() throws {
        guard let file = file, let url = storeURLProvider() else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(file)
        try data.write(to: url, options: [.atomic])
    }
}

// MARK: - Fingerprint helpers

public enum SSHKeyFingerprint {
    /// Compute the OpenSSH-style SHA256 fingerprint for a public key.
    public static func sha256(of key: NIOSSHPublicKey) -> String {
        var buf = ByteBufferAllocator().buffer(capacity: 256)
        _ = key.write(to: &buf)
        let bytes = buf.readBytes(length: buf.readableBytes) ?? []
        let digest = SHA256.hash(data: Data(bytes))
        return "SHA256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The form OpenSSH prints (`ssh-keygen -lf`, first-connection prompts).
    /// Fingerprints are stored as "SHA256:<hex>"; OpenSSH shows the same
    /// digest as unpadded base64. Anything unparseable is returned unchanged.
    public static func openSSH(_ fingerprint: String) -> String {
        guard fingerprint.hasPrefix("SHA256:") else { return fingerprint }
        let hex = Array(fingerprint.dropFirst("SHA256:".count))
        guard !hex.isEmpty, hex.count.isMultiple(of: 2) else { return fingerprint }
        var bytes = Data(capacity: hex.count / 2)
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(hex[index...index + 1]), radix: 16) else { return fingerprint }
            bytes.append(byte)
        }
        return "SHA256:" + bytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// Colon-separated hex pairs — the convention for TLS certificate
    /// fingerprints (`openssl x509 -fingerprint`). SSH keys use `openSSH(_:)`.
    public static func display(_ fingerprint: String) -> String {
        guard fingerprint.hasPrefix("SHA256:") else { return fingerprint }
        let hex = String(fingerprint.dropFirst("SHA256:".count))
        var pairs: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            pairs.append(String(hex[i..<j]))
            i = j
        }
        return "SHA256:" + pairs.joined(separator: ":")
    }
}

// MARK: - Validator

/// `NIOSSHClientServerAuthenticationDelegate` that:
///   * captures the server's host-key fingerprint synchronously, and
///   * fails the handshake if a previously-trusted fingerprint doesn't match.
///
/// First-use confirmation is *not* done here — that requires a trust decision
/// (a UI dialog for the GUI, a flag check for the CLI). `SFTPClient.connect`
/// first fetches an unknown host's fingerprint with a credential-free key
/// exchange, asks its `onUnknownHostKey` closure, and only then connects for
/// real with the approved fingerprint as `expected`.
public final class CapturingHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {

    /// Set when constructed for a known-host connection. Mismatch → handshake fails.
    public let expected: String?

    private let lock = NSLock()
    private var _captured: String?
    private var _transport: NIOSSHNegotiatedTransport?

    public init(expected: String? = nil) {
        self.expected = expected
    }

    /// Fingerprint captured during the handshake (if any).
    public var captured: String? {
        lock.lock(); defer { lock.unlock() }
        return _captured
    }

    /// What the latest key exchange settled on, and with which host key.
    var security: ConnectionSecurity? {
        lock.lock(); defer { lock.unlock() }
        return _transport.map {
            .ssh(.init(keyExchange: $0.keyExchangeAlgorithm, hostKeyAlgorithm: $0.hostKeyAlgorithm,
                       hostKeyFingerprint: _captured, cipher: $0.cipher, mac: $0.mac,
                       serverVersion: $0.remoteVersion))
        }
    }

    public func negotiatedTransport(_ transport: NIOSSHNegotiatedTransport) {
        lock.lock(); defer { lock.unlock() }
        _transport = transport
    }

    public func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let fingerprint = SSHKeyFingerprint.sha256(of: hostKey)
        lock.lock()
        _captured = fingerprint
        lock.unlock()

        if let expected = expected, expected != fingerprint {
            validationCompletePromise.fail(HostKeyMismatchError(
                expected: expected, actual: fingerprint
            ))
            return
        }
        validationCompletePromise.succeed(())
    }
}

/// Why a first-contact key exchange was abandoned: the host's key isn't
/// trusted yet.
public struct UnknownHostKeyError: Error {
    public let fingerprint: String
}

public struct HostKeyMismatchError: LocalizedError {
    public let expected: String
    public let actual: String

    public var errorDescription: String? {
        "SSH host key changed — possible MITM attack. Expected \(SSHKeyFingerprint.openSSH(expected)), got \(SSHKeyFingerprint.openSSH(actual))."
    }
}
