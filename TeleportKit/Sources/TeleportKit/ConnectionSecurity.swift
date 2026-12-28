import Foundation

/// How an open connection is protected: what the client and the server agreed
/// on, as opposed to what either of them supports.
public enum ConnectionSecurity: Equatable, Sendable {
    case ssh(SSH)
    case tls(TLS)
    /// Plain FTP.
    case unencrypted

    public struct SSH: Equatable, Sendable {
        public var keyExchange: String
        public var hostKeyAlgorithm: String
        public var hostKeyFingerprint: String?
        public var cipher: String
        /// The agreed MAC, or nil when the cipher authenticates by itself.
        public var mac: String?
        /// What the server calls itself, e.g. `OpenSSH_9.9`.
        public var serverSoftware: String?

        public init(
            keyExchange: String, hostKeyAlgorithm: String, hostKeyFingerprint: String?,
            cipher: String, mac: String?, serverVersion: String?
        ) {
            self.keyExchange = keyExchange
            self.hostKeyAlgorithm = hostKeyAlgorithm
            self.hostKeyFingerprint = hostKeyFingerprint
            self.cipher = cipher
            // A MAC name is agreed on even with these, and then ignored.
            let authenticatesItself = cipher.contains("-gcm") || cipher.contains("poly1305")
            self.mac = authenticatesItself ? nil : mac
            self.serverSoftware = serverVersion.flatMap(Self.software(inVersion:))
        }

        /// `SSH-2.0-OpenSSH_9.9 comment` → `OpenSSH_9.9 comment`. The text is
        /// the server's to choose, so only printable ASCII gets through.
        static func software(inVersion version: String) -> String? {
            let printable = String(version.unicodeScalars.filter { (0x20...0x7E).contains($0.value) }.prefix(255))
            let parts = printable.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "SSH" else { return nil }
            let software = parts[2].trimmingCharacters(in: .whitespaces)
            return software.isEmpty ? nil : software
        }
    }

    public struct TLS: Equatable, Sendable {
        public var version: String
        public var cipherSuite: String

        public init(version: String, cipherSuite: String) {
            self.version = version
            self.cipherSuite = cipherSuite
        }

        /// The IANA name of a cipher suite, or its number if it isn't one that
        /// SecureTransport uses with TLS 1.2 or later.
        public static func name(ofCipherSuite id: UInt16) -> String {
            cipherSuites[id] ?? String(format: "0x%04X", Int(id))
        }

        private static let cipherSuites: [UInt16: String] = [
            0x1301: "TLS_AES_128_GCM_SHA256",
            0x1302: "TLS_AES_256_GCM_SHA384",
            0x1303: "TLS_CHACHA20_POLY1305_SHA256",
            0xC02B: "TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256",
            0xC02C: "TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384",
            0xC02F: "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256",
            0xC030: "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384",
            0xCCA8: "TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256",
            0xCCA9: "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256",
            0xC023: "TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA256",
            0xC024: "TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA384",
            0xC027: "TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256",
            0xC028: "TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA384",
            0xC009: "TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA",
            0xC00A: "TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA",
            0xC013: "TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA",
            0xC014: "TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA",
            0x009E: "TLS_DHE_RSA_WITH_AES_128_GCM_SHA256",
            0x009F: "TLS_DHE_RSA_WITH_AES_256_GCM_SHA384",
            0x0067: "TLS_DHE_RSA_WITH_AES_128_CBC_SHA256",
            0x006B: "TLS_DHE_RSA_WITH_AES_256_CBC_SHA256",
            0x0033: "TLS_DHE_RSA_WITH_AES_128_CBC_SHA",
            0x0039: "TLS_DHE_RSA_WITH_AES_256_CBC_SHA",
            0x009C: "TLS_RSA_WITH_AES_128_GCM_SHA256",
            0x009D: "TLS_RSA_WITH_AES_256_GCM_SHA384",
            0x003C: "TLS_RSA_WITH_AES_128_CBC_SHA256",
            0x003D: "TLS_RSA_WITH_AES_256_CBC_SHA256",
            0x002F: "TLS_RSA_WITH_AES_128_CBC_SHA",
            0x0035: "TLS_RSA_WITH_AES_256_CBC_SHA",
        ]
    }

    public struct Detail: Equatable, Sendable, Identifiable {
        public let label: String
        public let value: String
        /// The value is a name or number to compare letter by letter.
        public let isIdentifier: Bool
        public var id: String { label }

        public init(_ label: String, _ value: String, isIdentifier: Bool = false) {
            self.label = label
            self.value = value
            self.isIdentifier = isIdentifier
        }
    }

    /// The above as labelled values, for display.
    public var details: [Detail] {
        switch self {
        case .ssh(let ssh):
            var details = [Detail("Protocol", "SFTP over SSH 2.0")]
            if let software = ssh.serverSoftware { details.append(Detail("Server software", software)) }
            details.append(Detail("Key exchange", ssh.keyExchange, isIdentifier: true))
            details.append(Detail("Cipher", ssh.cipher, isIdentifier: true))
            details.append(ssh.mac.map { Detail("Integrity", $0, isIdentifier: true) }
                           ?? Detail("Integrity", "Built into the cipher"))
            details.append(Detail("Host key", ssh.hostKeyAlgorithm, isIdentifier: true))
            if let fingerprint = ssh.hostKeyFingerprint {
                details.append(Detail("Fingerprint", SSHKeyFingerprint.openSSH(fingerprint), isIdentifier: true))
            }
            return details
        case .tls(let tls):
            return [Detail("Protocol", "FTPS over \(tls.version)"),
                    Detail("Cipher suite", tls.cipherSuite, isIdentifier: true)]
        case .unencrypted:
            return [Detail("Protocol", "FTP"), Detail("Encryption", "None")]
        }
    }
}
