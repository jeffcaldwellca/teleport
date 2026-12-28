import XCTest
import NIOCore
import NIOPosix
import NIOSSH
import Citadel
@testable import TeleportKit

/// What a client reports about how its connection is protected.
final class ConnectionSecurityTests: XCTestCase {

    private final class AcceptAnyPassword: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password
        func requestReceived(request: NIOSSHUserAuthenticationRequest,
                             responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            responsePromise.succeed(.success)
        }
    }

    /// Enough for a login: nothing is ever asked of it.
    private struct EmptyServer: SFTPDelegate {
        func realPath(for path: String, context: SSHContext) async throws -> [SFTPPathComponent] {
            [SFTPPathComponent(filename: path, longname: path, attributes: .none)]
        }
        func fileAttributes(atPath path: String, context: SSHContext) async throws -> SFTPFileAttributes { SFTPFileAttributes() }
        func openFile(_ filePath: String, withAttributes: SFTPFileAttributes, flags: SFTPOpenFileFlags, context: SSHContext) async throws -> SFTPFileHandle { throw SFTPError.invalidResponse }
        func openDirectory(atPath path: String, context: SSHContext) async throws -> SFTPDirectoryHandle { throw SFTPError.invalidResponse }
        func removeFile(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode { .failure }
        func createDirectory(_ filePath: String, withAttributes: SFTPFileAttributes, context: SSHContext) async throws -> SFTPStatusCode { .failure }
        func removeDirectory(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode { .failure }
        func setFileAttributes(to attributes: SFTPFileAttributes, atPath path: String, context: SSHContext) async throws -> SFTPStatusCode { .failure }
        func addSymlink(linkPath: String, targetPath: String, context: SSHContext) async throws -> SFTPStatusCode { .failure }
        func readSymlink(atPath path: String, context: SSHContext) async throws -> [SFTPPathComponent] { throw SFTPError.invalidResponse }
        func rename(oldPath: String, newPath: String, flags: UInt32, context: SSHContext) async throws -> SFTPStatusCode { .failure }
    }

    private func freePort() throws -> Int {
        let probe = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).wait()
        defer { try? probe.close().wait() }
        return try XCTUnwrap(probe.localAddress?.port)
    }

    func test_sftp_reportsWhatWasNegotiated_whileConnected() async throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let port = try freePort()
        let server = try await SSHServer.host(
            host: "127.0.0.1", port: port, hostKeys: [hostKey], authenticationDelegate: AcceptAnyPassword()
        )
        server.enableSFTP(withDelegate: EmptyServer())
        let client = SFTPClient(
            connection: Connection(host: "127.0.0.1", port: port, username: "alice", connectionProtocol: .sftp),
            password: "secret",
            hostKeyStore: SSHHostKeyStore(storeURL: nil),
            onUnknownHostKey: { _, _, _ in true },
            agent: nil
        )

        let before = await client.security()
        try await client.connect()
        let connected = await client.security()
        await client.disconnect()
        let after = await client.security()
        try await server.close()

        guard case .ssh(let ssh) = connected else { return XCTFail("Expected SSH details, got \(String(describing: connected))") }
        XCTAssertTrue(ssh.keyExchange.hasPrefix("curve25519-sha256") || ssh.keyExchange.hasPrefix("ecdh-sha2-"), ssh.keyExchange)
        XCTAssertEqual(ssh.hostKeyAlgorithm, "ssh-ed25519")
        XCTAssertEqual(ssh.hostKeyFingerprint, SSHKeyFingerprint.sha256(of: hostKey.publicKey))
        XCTAssertTrue(ssh.cipher.hasSuffix("-gcm@openssh.com"), ssh.cipher)
        XCTAssertNil(ssh.mac, "AES-GCM ignores the MAC that was agreed on")
        XCTAssertNotNil(ssh.serverSoftware)
        // Shown the way ssh-keygen and the host key prompt show it.
        XCTAssertEqual(connected?.details.last?.value,
                       SSHKeyFingerprint.openSSH(SSHKeyFingerprint.sha256(of: hostKey.publicKey)))
        XCTAssertNil(before)
        XCTAssertNil(after)
    }

    func test_plainFTP_isReportedAsUnencrypted() async throws {
        let server = try FakeFTPServer()
        defer { server.stop() }
        let client = FTPClient(
            connection: Connection(host: "127.0.0.1", port: server.port, username: "test", connectionProtocol: .ftp),
            password: ""
        )

        try await client.connect()
        let connected = await client.security()
        await client.disconnect()
        let after = await client.security()

        XCTAssertEqual(connected, .unencrypted)
        XCTAssertNil(after)
    }

    func test_mac_isKeptForACipherThatNeedsOne() {
        func mac(with cipher: String) -> String? {
            ConnectionSecurity.SSH(keyExchange: "k", hostKeyAlgorithm: "h", hostKeyFingerprint: nil,
                                   cipher: cipher, mac: "hmac-sha2-256", serverVersion: nil).mac
        }
        XCTAssertEqual(mac(with: "aes256-ctr"), "hmac-sha2-256")
        XCTAssertNil(mac(with: "aes256-gcm@openssh.com"))
        XCTAssertNil(mac(with: "chacha20-poly1305@openssh.com"))
    }

    func test_serverSoftware_isTakenFromTheVersionString() {
        let software = ConnectionSecurity.SSH.software(inVersion:)
        XCTAssertEqual(software("SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13"), "OpenSSH_9.6p1 Ubuntu-3ubuntu13")
        XCTAssertEqual(software("SSH-2.0-Odd\u{1B}[31m\u{202E}Server\r"), "Odd[31mServer")
        XCTAssertNil(software("SSH-2.0-"))
        XCTAssertNil(software("220 ready"))
    }

    func test_cipherSuiteNames() {
        XCTAssertEqual(ConnectionSecurity.TLS.name(ofCipherSuite: 0xC030), "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384")
        XCTAssertEqual(ConnectionSecurity.TLS.name(ofCipherSuite: 0x00FF), "0x00FF")
    }
}
