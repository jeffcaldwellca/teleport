// SFTPClient.swift
// SFTP implementation using Citadel (orlandos-nl/Citadel) which wraps SwiftNIO + SwiftNIOSSH.
// Passwords and ed25519 key auth are supported.

import Foundation
import CryptoKit
import Citadel
import NIOCore
import NIOPosix
import NIOSSH
import Logging
import Darwin

public actor SFTPClient: RemoteClient {

    private let connection: Connection
    private let password: String
    private let hostKeyStore: SSHHostKeyStore
    private let keyReader: @Sendable (URL) async throws -> Data
    private let onUnknownHostKey: @Sendable (String, Int, String) async -> Bool
    private let passphraseProvider: @Sendable (String, Bool) async -> String?
    private let interactivePromptProvider: InteractivePromptProvider
    private let agent: SSHAgent?

    private var ssh: SSHClient?
    private var sftp: Citadel.SFTPClient?
    /// Saw the handshake of the current connection, and sees any rekeying.
    private var handshake: CapturingHostKeyValidator?

    /// The event loop this client's connection runs on. Each connection
    /// attempt gets one of its own because shutting it down is the only way
    /// to close a connection Citadel has given up on: after a failed
    /// handshake or rejected login Citadel neither closes the socket nor
    /// hands it back, and the server keeps such a session open until its
    /// login timeout — a few of those and sshd starts turning connections away.
    private let eventLoopGroup = OwnedEventLoopGroup()

    /// Set while the configured key file is the credential being offered, to
    /// explain an RSA rejection (see `connect`).
    private var offeringRSAKeyFile = false

    /// - Parameters:
    ///   - hostKeyStore: where trusted host-key fingerprints are looked up and
    ///     recorded. Defaults to `.shared` (the app's Application Support
    ///     store) purely as a harmless default for ad hoc/test use — real
    ///     callers should pass one explicitly when the default's persistence
    ///     location matters.
    ///   - keyReader: reads the bytes of an SSH private key file. Defaults to
    ///     a plain `Data(contentsOf:)`. The GUI app supplies a closure that
    ///     tries a sandbox-scoped bookmark first, falling back to a direct read.
    ///   - onUnknownHostKey: asked to trust a host key seen for the first time
    ///     (host, port, fingerprint) → trust? Called before any credentials are
    ///     sent to the host. Defaults to `false` (fail closed).
    ///     The GUI app supplies a closure that shows a confirmation dialog.
    ///   - passphraseProvider: asked for the passphrase of an encrypted key
    ///     file (key path, is-this-a-retry-after-a-wrong-one) → passphrase, or
    ///     nil to give up. Defaults to nil: encrypted keys fail closed.
    ///   - interactivePromptProvider: asked to answer a keyboard-interactive
    ///     challenge the password can't (a verification code, a custom PAM
    ///     prompt): one answer per prompt, or nil to give up. Defaults to
    ///     giving up. The GUI shows a sheet; `tport` asks on the terminal.
    ///   - agent: the ssh-agent to take keys from when the connection has
    ///     `useSSHAgent` on. Defaults to the one in `SSH_AUTH_SOCK`.
    public init(
        connection: Connection,
        password: String,
        hostKeyStore: SSHHostKeyStore = .shared,
        keyReader: @escaping @Sendable (URL) async throws -> Data = { url in try Data(contentsOf: url) },
        onUnknownHostKey: @escaping @Sendable (String, Int, String) async -> Bool = { _, _, _ in false },
        passphraseProvider: @escaping @Sendable (String, Bool) async -> String? = { _, _ in nil },
        interactivePromptProvider: @escaping InteractivePromptProvider = { _ in nil },
        agent: SSHAgent? = .fromEnvironment
    ) {
        self.passphraseProvider = passphraseProvider
        self.interactivePromptProvider = interactivePromptProvider
        self.agent = agent
        self.connection = connection
        self.password   = password
        self.hostKeyStore = hostKeyStore
        self.keyReader = keyReader
        self.onUnknownHostKey = onUnknownHostKey
    }

    /// Citadel logs every request at `info`; with swift-log's default handler
    /// that lands on stderr, burying tport's own output.
    private static let logger: Logger = {
        var logger = Logger(label: "teleport.sftp")
        logger.logLevel = .warning
        return logger
    }()

    // MARK: - Connect

    /// The connect under way, if any; see `connect()`.
    private var connectInFlight: Task<Void, Error>?

    public func connect() async throws {
        // Callers that reconnect at the same moment (a navigation and a
        // scheduled refresh both finding the session dropped) share one
        // attempt. Run separately, the second tore down the first's half-built
        // session, the first's failure then closed the second's, and both
        // asked for the key's passphrase or a one-time code.
        if let inFlight = connectInFlight { return try await inFlight.value }
        let attempt = Task { try await performConnect() }
        connectInFlight = attempt
        defer { connectInFlight = nil }
        // The caller that started it can still call it off (a tab closed or a
        // transfer cancelled mid-login), as when it ran in the caller's task.
        try await withTaskCancellationHandler {
            try await attempt.value
        } onCancel: {
            attempt.cancel()
        }
    }

    private func performConnect() async throws {
        // Reconnect-safe: tear down any previous session first so a reconnect
        // (e.g. the browser's self-heal path) doesn't leak the old SSH channel
        // and its NIO resources.
        if ssh != nil || sftp != nil { await disconnect() }

        let credentials = buildCredentials()

        // Host-key validation:
        //   1. Look up any previously-trusted fingerprint for this host:port.
        //   2. If there is none, learn the key and get it confirmed *before*
        //      authenticating (see `confirmUnknownHostKey`).
        //   3. Connect pinned to that fingerprint: a mismatch fails the
        //      handshake (MITM defence) before any credentials are sent.
        var expected = await hostKeyStore.fingerprint(for: connection.host, port: connection.port)
        if expected == nil {
            expected = try await confirmUnknownHostKey()
        }
        let validator = CapturingHostKeyValidator(expected: expected)

        // One credential per connection attempt, moving on when the server
        // rejects it. Offering them all on a single connection would be
        // cheaper, but then the key file would have to be read (and its
        // passphrase asked for) before knowing whether an agent key gets in.
        // The server closes a connection whose authentication failed, so
        // nothing is left behind.
        var connected: SSHClient?
        for (index, credential) in credentials.enumerated() {
            let offer: NIOSSHUserAuthenticationOffer.Offer
            switch credential {
            case .ready(let ready): offer = ready
            // Only now — once anything ahead of it has been turned down — is
            // the key file read and, if need be, its passphrase asked for.
            case .keyFile:          offer = try await keyFileOffer()
            }
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            let sequence = SSHAuthSequence(username: connection.username, primary: offer, followUps: followUps(after: offer))
            do {
                connected = try await SSHClient.connect(
                    host: connection.host,
                    port: connection.port,
                    authenticationMethod: .custom(sequence),
                    hostKeyValidator: .custom(validator),
                    reconnect: .never,
                    algorithms: SSHTransport.algorithms,
                    group: group
                )
                eventLoopGroup.adopt(group)
                break
            } catch {
                // Closes the abandoned connection (see `eventLoopGroup`).
                try? await group.shutdownGracefully()

                if let mismatch = error as? HostKeyMismatchError {
                    throw RemoteClientError.hostKeyMismatch(
                        host: connection.host, port: connection.port,
                        expected: mismatch.expected, actual: mismatch.actual
                    )
                }
                let hasMore = index < credentials.count - 1
                // An agent key that couldn't be used to sign (the user said
                // no, the token is unplugged) is one more key that didn't
                // work — not a reason to give up on the rest.
                if error is SSHAgent.Failure, hasMore { continue }

                let failure = translateConnectFailure(error)
                guard case RemoteClientError.authenticationFailed = failure else { throw failure }
                if hasMore { continue }   // rejected: try the next credential
                if let why = Self.explainRefusal(of: sequence.lastOffer, user: connection.username,
                                                 keyName: keyFileName, hasPassword: !password.isEmpty,
                                                 primaryAccepted: sequence.primaryWasAccepted,
                                                 serverStillAccepts: sequence.methodsServerStillAccepts) {
                    throw RemoteClientError.authenticationRejected(why)
                }
                if case .keyFile = credential, offeringRSAKeyFile {
                    throw RemoteClientError.authenticationRejected(
                        "The server rejected this RSA key. Teleport can only use RSA keys with the older SHA-1 " +
                        "signature, which current OpenSSH servers refuse even for keys they know. Use an ed25519 " +
                        "or ECDSA key for this server."
                    )
                }
                throw failure
            }
        }
        guard let client = connected else { throw RemoteClientError.authenticationFailed }
        ssh = client
        handshake = validator

        do {
            sftp = try await client.openSFTP(logger: Self.logger)
        } catch {
            await disconnect()
            throw translateConnectFailure(error)
        }
    }

    /// First contact with a host: learn its key and ask `onUnknownHostKey`
    /// whether to trust it, returning the fingerprint to pin.
    ///
    /// Asking only after a full connect would hand the password to a server
    /// nobody has vouched for, so the key is fetched by `HostKeyProbe` — a
    /// bare key exchange that carries no credentials and never authenticates.
    private func confirmUnknownHostKey() async throws -> String {
        let fingerprint: String
        do {
            fingerprint = try await HostKeyProbe.fingerprint(host: connection.host, port: connection.port)
        } catch {
            throw translateConnectFailure(error)
        }

        guard await onUnknownHostKey(connection.host, connection.port, fingerprint) else {
            throw RemoteClientError.hostKeyUntrusted(
                host: connection.host, port: connection.port, fingerprint: fingerprint
            )
        }
        // A failed disk write only costs a repeat prompt next time; this
        // connection still pins the fingerprint the user just approved.
        try? await hostKeyStore.record(
            host: connection.host, port: connection.port, fingerprint: fingerprint
        )
        return fingerprint
    }

    /// Neither SwiftNIO's `NIOConnectionError` nor Citadel's error types
    /// (`AuthenticationFailed`, `SSHClientError`, `CitadelError`, …) conform to
    /// `LocalizedError`. Foundation therefore bridges them to a bare NSError,
    /// and every caller that reports `error.localizedDescription` — which is
    /// what the GUI's alerts and the connection editor's test button do —
    /// renders them as "The operation couldn't be completed.
    /// (NIOPosix.NIOConnectionError error 1.)": no host, no port, no reason.
    ///
    /// Translate them at this boundary so a failed connect always says what
    /// actually went wrong. `FTPClient` already reports at this level of
    /// detail; this brings SFTP in line.
    private func translateConnectFailure(_ error: Error) -> Error {
        let target = "\(connection.host):\(connection.port)"

        if error is AuthenticationFailed { return RemoteClientError.authenticationFailed }
        if let ssh = error as? SSHClientError, case .allAuthenticationOptionsFailed = ssh {
            return RemoteClientError.authenticationFailed
        }

        switch error {
        case let nio as NIOConnectionError:
            // DNS failures carry no `connectionErrors` — report the lookup instead.
            if let dns = nio.dnsAError ?? nio.dnsAAAAError {
                return RemoteClientError.connectionFailed(
                    "Could not resolve \(connection.host) — \(dns)"
                )
            }
            let reasons = nio.connectionErrors
                .map { String(describing: $0.error) }
                .joined(separator: "; ")
            return RemoteClientError.connectionFailed(
                "Could not reach \(target)\(reasons.isEmpty ? "" : " — \(reasons)"). " +
                "Check that the host, port, and protocol are correct."
            )

        // Anything already carrying its own message (including RemoteClientError)
        // is left alone — it already survives `localizedDescription`.
        case let localized as LocalizedError where localized.errorDescription != nil:
            return error

        default:
            return RemoteClientError.connectionFailed("Could not connect to \(target) — \(error)")
        }
    }

    /// Why the server wouldn't take the credential, when its reply shows the
    /// *kind* of credential is the problem rather than its value — the
    /// server lists what it will still accept in every refusal. Nil when the
    /// server still takes that kind: then the credential itself was wrong,
    /// and a plain "Authentication failed" is the honest answer.
    ///
    /// Follow-ups (the password as a second step, keyboard-interactive) have
    /// already been offered by the time this is asked, so what's left to
    /// explain is a server wanting something this connection can't give.
    static func explainRefusal(
        of offer: NIOSSHUserAuthenticationOffer.Offer,
        user: String,
        keyName: String,
        hasPassword: Bool,
        primaryAccepted: Bool,
        serverStillAccepts: NIOSSHAvailableUserAuthenticationMethods?
    ) -> String? {
        guard let accepts = serverStillAccepts else { return nil }
        let unsupported = "an authentication method Teleport doesn\u{2019}t support (such as host-based). " +
                          "Other SSH clients that support it will log in."

        switch offer {
        case .password where !accepts.contains(.password):
            if accepts.contains(.publicKey) {
                return "The server doesn\u{2019}t accept passwords for \(user); it accepts SSH keys."
            }
            return "The server doesn\u{2019}t accept passwords for \(user); it asks for \(unsupported)"

        case .privateKey where !accepts.contains(.publicKey):
            let wants = accepts.contains(.password) && !hasPassword
                ? "a password, and this connection has none configured."
                : unsupported
            if primaryAccepted {
                return "The server accepted the key \(keyName) for \(user) but also requires a second factor: \(wants)"
            }
            return "The server doesn\u{2019}t accept SSH keys for \(user) (\(keyName) was offered); it wants \(wants)"

        default:
            return nil
        }
    }

    // MARK: - Keyboard-interactive

    /// What to offer on the same connection if the server gets part-way with
    /// `primary` (see `SSHAuthSequence`): the password as a second step —
    /// the one case a key and a password are both sent — and then
    /// keyboard-interactive, which answers a lone password prompt with the
    /// password and asks the user about anything else.
    private func followUps(after primary: NIOSSHUserAuthenticationOffer.Offer) -> [NIOSSHUserAuthenticationOffer.Offer] {
        var followUps: [NIOSSHUserAuthenticationOffer.Offer] = []
        if !password.isEmpty, case .privateKey = primary {
            followUps.append(.password(.init(password: password)))
        }
        followUps.append(.keyboardInteractive(.init(responder: keyboardInteractiveResponder())))
        return followUps
    }

    /// Challenges per connection before giving up on a server that never
    /// stops asking.
    private static let keyboardInteractiveRounds = 10

    private func keyboardInteractiveResponder() -> NIOSSHKeyboardInteractiveResponder {
        let state = KeyboardInteractiveState()
        return { [self] challenge, promise in
            Task {
                do {
                    promise.succeed(try await self.answer(challenge, state: state))
                } catch {
                    promise.fail(error)
                }
            }
        }
    }

    /// Answers across the challenges of one connection.
    private final class KeyboardInteractiveState: @unchecked Sendable {
        private let lock = NSLock()
        private var _passwordTried = false
        private var _rounds = 0
        /// True exactly once: the configured password answers the first lone
        /// hidden prompt. A second one means it was wrong — then the user is asked.
        func claimPasswordAnswer() -> Bool {
            lock.withLock { defer { _passwordTried = true }; return !_passwordTried }
        }
        func nextRound() -> Int { lock.withLock { _rounds += 1; return _rounds } }
    }

    private func answer(_ nioChallenge: NIOSSHKeyboardInteractiveChallenge, state: KeyboardInteractiveState) async throws -> [String] {
        let challenge = KeyboardInteractiveChallenge(
            name: nioChallenge.name, instruction: nioChallenge.instruction,
            prompts: nioChallenge.prompts.map { .init(text: $0.text, echo: $0.echo) }
        )
        guard state.nextRound() <= Self.keyboardInteractiveRounds else {
            throw RemoteClientError.authenticationRejected(
                "The server kept asking for more information without finishing the login."
            )
        }
        // Nothing asked (a server showing text, or finishing a round): nothing to say.
        if challenge.prompts.isEmpty { return [] }

        let lonePasswordPrompt = challenge.prompts.count == 1 && !challenge.prompts[0].echo
        if lonePasswordPrompt, !password.isEmpty, state.claimPasswordAnswer() {
            return [password]
        }
        guard let answers = await interactivePromptProvider(challenge), answers.count == challenge.prompts.count else {
            throw RemoteClientError.authenticationRejected(
                "The server asked for more to log in \u{2014} \(challenge.promptSummary) \u{2014} and no answer was given."
            )
        }
        return answers
    }

    /// The configured key file's name, for messages.
    private var keyFileName: String {
        let name = (connection.sshKeyPath as NSString).lastPathComponent
        return name.isEmpty ? "the SSH key" : name
    }

    /// Agent keys offered per connection. Servers allow only a few tries
    /// (OpenSSH's `MaxAuthTries` defaults to 6) and one must be left for the
    /// key file or password that follows.
    private static let agentKeyLimit = 5

    private enum Credential {
        case ready(NIOSSHUserAuthenticationOffer.Offer)
        /// The configured key file, loaded when its turn comes.
        case keyFile
    }

    /// The credentials to offer, in the order `ssh` uses: agent keys, then
    /// the key file, then the password.
    private func buildCredentials() -> [Credential] {
        var credentials: [Credential] = []
        if connection.useSSHAgent, let agent {
            // An agent that can't be reached contributes nothing; it doesn't
            // stop the connection. Each key is offered without a signature
            // first, and signed with only if the server says it would take
            // it: signing can mean a Touch ID or confirmation prompt
            // (1Password, Secretive, `ssh-add -c`), which keys the server
            // doesn't know must never cost the user.
            credentials += agent.privateKeys(limit: Self.agentKeyLimit).map {
                .ready(.privateKey(.init(privateKey: $0, queryFirst: true)))
            }
        }
        // If the user configured a key path, the password is never offered.
        // Silently falling back to password auth is dangerous — it leaks
        // whatever string is in the password field over the wire when the
        // user thought they were using a key.
        if connection.sshKeyPath.isEmpty {
            credentials.append(.ready(.password(.init(password: password))))
        } else {
            credentials.append(.keyFile)
        }
        return credentials
    }

    /// How many times a passphrase is asked for before giving up.
    private static let passphraseAttempts = 3

    private func keyFileOffer() async throws -> NIOSSHUserAuthenticationOffer.Offer {
        let keyURL = URL(fileURLWithPath: (connection.sshKeyPath as NSString).expandingTildeInPath)
        let keyData = try await keyReader(keyURL)

        guard let keyText = String(data: keyData, encoding: .utf8) else {
            throw RemoteClientError.authenticationRejected(
                "SSH key at \(keyURL.path) isn't a readable text key file (OpenSSH/PEM)."
            )
        }

        offeringRSAKeyFile = SSHPrivateKeyFile.isRSA(keyText)

        var passphrase: String?
        var asked = 0
        while true {
            do {
                let key = try SSHPrivateKeyFile.privateKey(from: keyText, passphrase: passphrase)
                return .privateKey(.init(privateKey: key))
            } catch let failure as SSHPrivateKeyFile.Failure {
                switch failure {
                case .passphraseRequired, .wrongPassphrase:
                    guard asked < Self.passphraseAttempts,
                          let entered = await passphraseProvider(keyURL.path, failure == .wrongPassphrase) else {
                        throw RemoteClientError.authenticationRejected(
                            "The SSH key \(keyURL.lastPathComponent) is protected by a passphrase, and it wasn\u{2019}t unlocked."
                        )
                    }
                    asked += 1
                    passphrase = entered
                case .unsupported(let why):
                    throw RemoteClientError.authenticationRejected(why)
                }
            }
        }
    }

    // MARK: - Disconnect

    public func disconnect() async {
        // Closing politely waits on the server. One that has stopped answering
        // mustn't hold the disconnect up (the transfer queue disconnects after
        // a stalled transfer); shutting the event loop down closes the socket
        // either way.
        await waitAtMost(.seconds(3), for: Task { await self.closePolitely() })
        // Let go of the clients before the loop shuts down: freeing them
        // schedules work on it, and work scheduled on a loop that has shut
        // down is an error in SwiftNIO (a crash in later versions). The close
        // above reads them through `self` rather than keeping copies, so after
        // a normal close these are the last references.
        sftp = nil
        ssh = nil
        handshake = nil
        await eventLoopGroup.shutdown()
    }

    public func security() async -> ConnectionSecurity? {
        guard let ssh, ssh.isConnected else { return nil }
        return handshake?.security
    }

    private func closePolitely() async {
        try? await sftp?.close()
        try? await ssh?.close()
    }

    // MARK: - List Directory

    public func listDirectory(at absolutePath: String) async throws -> [FileItem] {
        do { return try await performListing(at: absolutePath) }
        catch { throw Self.mapped(error, path: absolutePath) }
    }

    private func performListing(at absolutePath: String) async throws -> [FileItem] {
        guard let sftp else { throw RemoteClientError.notConnected }

        // listDirectory returns [SFTPMessage.Name]; each Name contains a batch of SFTPPathComponent entries
        let batches = try await sftp.listDirectory(atPath: absolutePath)
        let entries = batches.flatMap(\.components)

        return entries.compactMap { entry -> FileItem? in
            guard let name = RemotePath.sanitizedFilename(entry.filename) else { return nil }
            let path = absolutePath.hasSuffix("/")
                ? "\(absolutePath)\(name)"
                : "\(absolutePath)/\(name)"
            let attrs = entry.attributes

            return FileItem(
                name: name,
                path: path,
                isDirectory: attrs.isDirectory,
                isSymlink: attrs.isSymlink,
                size: attrs.size.map(Int64.init),
                modifiedDate: attrs.modifiedDate,
                permissions: attrs.permissions.map { String($0, radix: 8) },
                owner: attrs.uidgid.map { String($0.userId) },
                group: attrs.uidgid.map { String($0.groupId) }
            )
        }
    }

    // MARK: - Download

    public func download(
        remotePath: String,
        to localURL: URL,
        resume: Bool,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        do { try await performDownload(remotePath: remotePath, to: localURL, resume: resume, progress: progress) }
        catch { throw Self.mapped(error, path: remotePath) }
    }

    private func performDownload(
        remotePath: String,
        to localURL: URL,
        resume: Bool,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }

        let attrs = try await sftp.getAttributes(at: remotePath)
        let total = attrs.size.map(Int64.init) ?? 0

        // Resume from staged bytes when asked and they're fewer than the
        // source; otherwise start clean.
        let startOffset = UInt64(DownloadStaging.resumeOffset(for: localURL, resume: resume, total: total))

        let file = try await sftp.openFile(filePath: remotePath, flags: .read)
        // Large files are read over several SFTP channels at once (see
        // `downloadChannels`); `files[0]` is the primary handle.
        let extras = total - Int64(startOffset) >= Self.multiChannelThreshold
            ? await openExtraReadChannels(for: remotePath) : []
        let files = [file] + extras.map(\.file)
        do {
            // Written to a staging file (see DownloadStaging); not truncated
            // when resuming so prior bytes survive.
            let fh = try DownloadStaging.openPartial(for: localURL, truncate: startOffset == 0)
            defer { try? fh.close() }
            if startOffset > 0 { try fh.seek(toOffset: startOffset) }

            var offset = startOffset          // next byte to write locally
            var nextRequest = startOffset     // next offset to ask the server for
            let chunkSize = Self.transferChunkSize
            progress(Int64(offset), total)

            // Keep several read requests in flight (see `pipelineDepth`) and
            // write their replies in order. Without a known size there's no
            // telling where to stop asking, so that case stays one at a time.
            let depth = total > 0 ? Self.pipelineDepth : 1
            var inFlight: [Task<ByteBuffer, Error>] = []
            var requestCount = 0
            defer { inFlight.forEach { $0.cancel() } }

            while true {
                try Task.checkCancellation()
                while inFlight.count < depth,
                      total > 0 ? nextRequest < UInt64(total) : inFlight.isEmpty {
                    let at = nextRequest
                    let source = files[requestCount % files.count]
                    requestCount += 1
                    inFlight.append(Task { try await source.read(from: at, length: UInt32(chunkSize)) })
                    nextRequest += UInt64(chunkSize)
                }
                guard !inFlight.isEmpty else { break }       // everything requested and written
                var buf = try await valueUnlessCancelled(inFlight.removeFirst())
                guard buf.readableBytes > 0 else { break }   // EOF
                let chunk = buf.readData(length: buf.readableBytes) ?? Data()
                try fh.write(contentsOf: chunk)   // throwing write: disk-full must fail the transfer
                offset += UInt64(chunk.count)
                progress(Int64(offset), total)

                // A short read mid-file: the requests already in flight assumed
                // a full chunk here, so drop them and ask again from where the
                // data really ends.
                if chunk.count < chunkSize, !inFlight.isEmpty {
                    inFlight.forEach { $0.cancel() }
                    inFlight.removeAll()
                    nextRequest = offset
                }
            }
            try await file.close()
            await closeExtraReadChannels(extras)

            // Integrity check: EOF alone isn't proof we got the whole file if
            // the server reported a size up front.
            if total > 0 && Int64(offset) != total {
                throw RemoteClientError.transferFailed(
                    "Incomplete download: received \(offset) of \(total) bytes"
                )
            }
            try fh.close()
            try DownloadStaging.commit(to: localURL)
        } catch {
            if Task.isCancelled {
                abandon(extras)
            } else {
                try? await file.close()
                await closeExtraReadChannels(extras)
            }
            DownloadStaging.discardEmptyPartial(for: localURL)
            throw error
        }
    }

    private typealias ReadChannel = (client: Citadel.SFTPClient, file: SFTPFile)

    /// Open additional SFTP channels on this SSH connection, each with its own
    /// handle on `remotePath`. Best effort: a server that refuses more
    /// channels (e.g. a low `MaxSessions`) just leaves the download on fewer.
    private func openExtraReadChannels(for remotePath: String) async -> [ReadChannel] {
        guard let ssh else { return [] }
        var channels: [ReadChannel] = []
        for _ in 1..<Self.downloadChannels {
            guard let client = try? await ssh.openSFTP(logger: Self.logger) else { break }
            guard let file = try? await client.openFile(filePath: remotePath, flags: .read) else {
                try? await client.close()
                break
            }
            channels.append((client, file))
        }
        return channels
    }

    /// After a cancel: closing a file is a request, and the server may be the
    /// reason for cancelling, so don't wait on it (or queue more requests
    /// behind it that would land after the connection is shut). Dropping the
    /// extra channels releases their handles on the server; the main file's
    /// handle goes with the session.
    private func abandon(_ channels: [ReadChannel]) {
        for channel in channels {
            Task { try? await channel.client.close() }
        }
    }

    private func closeExtraReadChannels(_ channels: [ReadChannel]) async {
        for channel in channels {
            try? await channel.file.close()
            try? await channel.client.close()
        }
    }

    /// Bytes per SFTP read/write request. Citadel splits writes at 32,000
    /// bytes, so anything larger would cost an extra round trip per chunk.
    private static let transferChunkSize: Int = 32_000

    /// Read/write requests kept in flight at once (~1 MB). SFTP answers each
    /// request individually; waiting for every reply before sending the next
    /// caps throughput at one chunk per network round trip.
    private static let pipelineDepth = 32

    /// SFTP channels a large download is spread across. SwiftNIO SSH fixes
    /// each channel's receive window at 128 KB, so a single channel can take
    /// in at most that much per network round trip no matter how many reads
    /// are pipelined; every extra channel adds another window. Kept well
    /// under OpenSSH's default `MaxSessions` of 10.
    private static let downloadChannels = 6

    /// Downloads smaller than this aren't worth the extra channel setup.
    private static let multiChannelThreshold: Int64 = 4 * 1024 * 1024

    // MARK: - File Existence Check

    public func fileExists(at remotePath: String) async -> Bool {
        guard let sftp else { return false }
        return (try? await sftp.getAttributes(at: remotePath)) != nil
    }

    public func remoteModifiedDate(at remotePath: String) async -> Date? {
        guard let sftp else { return nil }
        return try? await sftp.getAttributes(at: remotePath).modifiedDate
    }

    // MARK: - Upload

    public func upload(
        from localURL: URL,
        remotePath: String,
        resume: Bool,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        do { try await performUpload(from: localURL, remotePath: remotePath, resume: resume, progress: progress) }
        catch { throw Self.mapped(error, path: remotePath) }
    }

    private func performUpload(
        from localURL: URL,
        remotePath: String,
        resume: Bool,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let total = (attrs[.size] as? Int64) ?? 0
        let fh = try FileHandle(forReadingFrom: localURL)
        defer { try? fh.close() }

        // Resume from the partial remote file when asked and it's smaller than
        // the source; otherwise create/truncate.
        var startOffset: UInt64 = 0
        if resume,
           let remoteSize = try? await sftp.getAttributes(at: remotePath).size,
           remoteSize > 0, total > 0, Int64(remoteSize) < total {
            startOffset = UInt64(remoteSize)
            try fh.seek(toOffset: startOffset)
        }

        let openFlags: SFTPOpenFileFlags = startOffset > 0 ? [.write] : [.write, .create, .truncate]
        let file = try await sftp.openFile(filePath: remotePath, flags: openFlags)
        do {
            let chunkSize = Self.transferChunkSize
            var offset = startOffset
            let allocator = ByteBufferAllocator()
            progress(Int64(offset), total)

            // Keep several write requests in flight (see `pipelineDepth`);
            // progress advances as the oldest one is acknowledged.
            var inFlight: [(end: UInt64, write: Task<Void, Error>)] = []
            defer { inFlight.forEach { $0.write.cancel() } }

            while true {
                try Task.checkCancellation()
                // Throwing read: readData(ofLength:) raises an Objective-C exception
                // on an I/O error (a USB or network volume gone mid-upload), which
                // Swift can't catch and which takes the whole app down.
                let chunk = try fh.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                let buf = allocator.buffer(bytes: chunk)
                let at = offset
                offset += UInt64(chunk.count)
                inFlight.append((offset, Task { try await file.write(buf, at: at) }))
                if inFlight.count >= Self.pipelineDepth {
                    let oldest = inFlight.removeFirst()
                    try await valueUnlessCancelled(oldest.write)
                    progress(Int64(oldest.end), total)
                }
            }
            while !inFlight.isEmpty {
                try Task.checkCancellation()
                let oldest = inFlight.removeFirst()
                try await valueUnlessCancelled(oldest.write)
                progress(Int64(oldest.end), total)
            }
            try await file.close()

            // Verify the remote file actually holds every byte we sent —
            // catches server-side truncation (e.g. disk full) that write calls
            // didn't surface.
            if total > 0,
               let remoteSize = try? await sftp.getAttributes(at: remotePath).size,
               Int64(remoteSize) != total {
                throw RemoteClientError.transferFailed(
                    "Incomplete upload: server has \(remoteSize) of \(total) bytes"
                )
            }
        } catch {
            if !Task.isCancelled { try? await file.close() }   // see `abandon(_:)`
            throw error
        }
    }

    // MARK: - Keep-Alive

    public func keepAlive() async {
        try? await ping()
    }

    public func ping() async throws {
        guard let sftp else { throw RemoteClientError.notConnected }
        _ = try await sftp.getRealPath(atPath: ".")
    }

    public func setModifiedDate(_ date: Date, at remotePath: String) async {
        guard let sftp else { return }
        var attrs = SFTPFileAttributes()
        attrs.accessModificationTime = .init(accessTime: date, modificationTime: date)
        try? await sftp.setAttributes(at: remotePath, to: attrs)
    }

    // MARK: - File Operations

    public func createDirectory(at absolutePath: String) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }
        do { try await sftp.createDirectory(atPath: absolutePath) }
        catch { throw Self.mapped(error, path: absolutePath) }
    }

    public func delete(at absolutePath: String, isDirectory: Bool) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }
        do {
            if isDirectory {
                try await sftp.rmdir(at: absolutePath)
            } else {
                try await sftp.remove(at: absolutePath)
            }
        } catch { throw Self.mapped(error, path: absolutePath) }
    }

    public func rename(from: String, to: String) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }
        do { try await sftp.rename(at: from, to: to) }
        catch { throw Self.mapped(error, path: from) }
    }

    public func setPermissions(_ octal: Int, at absolutePath: String) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }
        // UInt32(Int) traps on a negative value — reject it instead of crashing.
        guard let unsigned = UInt32(exactly: octal) else {
            throw RemoteClientError.unsupported("'\(octal)' isn't a valid permission value")
        }
        var attrs = SFTPFileAttributes()
        // Mask off file-type bits — only mode bits are settable per POSIX.
        attrs.permissions = unsigned & 0o7777
        do { try await sftp.setAttributes(at: absolutePath, to: attrs) }
        catch { throw Self.mapped(error, path: absolutePath) }
    }

    public func setOwnership(owner: String, group: String, at absolutePath: String) async throws {
        guard let sftp else { throw RemoteClientError.notConnected }
        guard let uid = UInt32(owner.trimmingCharacters(in: .whitespaces)),
              let gid = UInt32(group.trimmingCharacters(in: .whitespaces)) else {
            throw RemoteClientError.unsupported("SFTP ownership requires numeric User ID and Group ID (e.g. 1000)")
        }
        var attrs = SFTPFileAttributes()
        attrs.uidgid = .init(userId: uid, groupId: gid)
        do { try await sftp.setAttributes(at: absolutePath, to: attrs) }
        catch { throw Self.mapped(error, path: absolutePath) }
    }

    /// The server's answer to a request (SSH_FXP_STATUS) as one of our errors.
    /// Citadel throws these as its own types, which the app can't tell apart
    /// from a dropped connection: a folder the user can't read would trigger
    /// a reconnect, and a refused upload would be retried as if the network
    /// had failed.
    static func mapped(_ error: Error, path: String) -> Error {
        let status: SFTPMessage.Status
        if let s = error as? SFTPMessage.Status {
            status = s
        } else if case SFTPError.errorStatus(let s)? = error as? SFTPError {
            status = s
        } else {
            return error
        }
        switch status.errorCode {
        case .permissionDenied:            return RemoteClientError.permissionDenied
        case .noSuchFile:                  return RemoteClientError.fileNotFound(path)
        case .noConnection, .connectionLost: return RemoteClientError.connectionFailed(status.message)
        default:
            return RemoteClientError.serverRefused(status.message.isEmpty ? "\(status.errorCode)" : status.message)
        }
    }

}

// MARK: - Owned event loop group

/// Holds the event loop group of a live connection and shuts it down when the
/// connection ends — or when the client is simply dropped without
/// `disconnect()`, so its thread doesn't outlive it.
private final class OwnedEventLoopGroup: @unchecked Sendable {
    private let lock = NSLock()
    private var group: MultiThreadedEventLoopGroup?

    func adopt(_ newGroup: MultiThreadedEventLoopGroup) {
        let previous = lock.withLock { () -> MultiThreadedEventLoopGroup? in
            defer { group = newGroup }
            return group
        }
        previous?.shutdownGracefully { _ in }
    }

    func shutdown() async {
        let current = lock.withLock { () -> MultiThreadedEventLoopGroup? in
            defer { group = nil }
            return group
        }
        try? await current?.shutdownGracefully()
    }

    deinit {
        group?.shutdownGracefully { _ in }
    }
}

// MARK: - Abandoning a request

/// Waits for `task` unless the caller is cancelled first, in which case it
/// throws `CancellationError` at once and leaves `task` behind.
///
/// Citadel's requests wait on NIO futures, which don't respond to task
/// cancellation. A read or write the server never answers (a stalled server,
/// a black-holed path) would otherwise hold Cancel, Pause and the transfer
/// queue's stall watchdog until TCP gave up, which might be never. What's
/// left behind ends when its channel is closed.
func valueUnlessCancelled<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
    let race = FirstResult<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.attach(continuation)
            Task {
                do { race.finish(.success(try await task.value)) } catch { race.finish(.failure(error)) }
            }
        }
    } onCancel: {
        task.cancel()
        race.finish(.failure(CancellationError()))
    }
}

/// Waits for `task`, but no longer than `limit`.
func waitAtMost(_ limit: Duration, for task: Task<Void, Never>) async {
    let race = FirstResult<Void>()
    _ = try? await withCheckedThrowingContinuation { continuation in
        race.attach(continuation)
        Task { await task.value; race.finish(.success(())) }
        Task { try? await Task.sleep(for: limit); race.finish(.success(())) }
    }
}

/// Resumes a continuation with whichever result arrives first, whether that
/// is before or after the continuation itself is attached.
private final class FirstResult<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?
    private var settled = false

    func attach(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let early {
            lock.unlock()
            continuation.resume(with: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !settled else { lock.unlock(); return }
        settled = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            early = result
            lock.unlock()
        }
    }
}

// MARK: - Host key probe

/// Fetches a server's host-key fingerprint without logging in: runs the SSH
/// key exchange on a connection of its own, records the key the server
/// presents, refuses it, and closes the connection.
///
/// Done with SwiftNIO SSH directly rather than through Citadel because
/// Citadel leaves the TCP connection open when a handshake is refused — each
/// probe would hold a half-open session until the server's login timeout.
/// It offers the same algorithms (`SSHTransport`) as the real connection, so
/// the probe negotiates the same host key the connection will see.
///
/// All state is confined to the channel's event loop.
private final class HostKeyProbe: ChannelInboundHandler,
                                  NIOSSHClientServerAuthenticationDelegate,
                                  NIOSSHClientUserAuthenticationDelegate,
                                  @unchecked Sendable {
    typealias InboundIn = Any

    private static let timeout: TimeAmount = .seconds(30)

    private let result: EventLoopPromise<String>
    private var finished = false

    private init(result: EventLoopPromise<String>) {
        self.result = result
    }

    static func fingerprint(host: String, port: Int) async throws -> String {
        let loop = MultiThreadedEventLoopGroup.singleton.any()
        let probe = HostKeyProbe(result: loop.makePromise(of: String.self))

        let channel: Channel
        do {
            channel = try await connect(probe, host: host, port: port, on: loop)
        } catch {
            // Never reached a server: settle the promise so it isn't leaked.
            loop.execute { probe.finish(.failure(error)) }
            throw error
        }

        // A server that accepts the connection but never sends a key.
        let deadline = loop.scheduleTask(in: timeout) {
            probe.finish(.failure(RemoteClientError.connectionFailed(
                "\(host):\(port) did not present an SSH host key"
            )))
        }
        defer {
            deadline.cancel()
            channel.close(promise: nil)
        }
        return try await probe.result.futureResult.get()
    }

    private static func connect(
        _ probe: HostKeyProbe, host: String, port: Int, on loop: EventLoop
    ) async throws -> Channel {
        try await ClientBootstrap(group: loop)
            .connectTimeout(timeout)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    var configuration = SSHClientConfiguration(
                        userAuthDelegate: probe, serverAuthDelegate: probe
                    )
                    // The same ciphers the real connection offers, so a
                    // server reachable by one is reachable by the other.
                    configuration.transportProtectionSchemes = SSHTransport.schemes
                    try channel.pipeline.syncOperations.addHandlers(
                        NIOSSHHandler(role: .client(configuration),
                                      allocator: channel.allocator,
                                      inboundChildChannelInitializer: nil),
                        probe
                    )
                }
            }
            .connect(host: host, port: port)
            .get()
    }

    private func finish(_ outcome: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        result.completeWith(outcome)
    }

    // Key exchange reached the host key: record it and go no further.
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let fingerprint = SSHKeyFingerprint.sha256(of: hostKey)
        finish(.success(fingerprint))
        validationCompletePromise.fail(UnknownHostKeyError(fingerprint: fingerprint))
    }

    // Never reached (the key is always refused); offer nothing regardless.
    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        nextChallengePromise.succeed(nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(RemoteClientError.connectionFailed("the server closed the connection during the SSH handshake")))
        context.fireChannelInactive()
    }
}

// MARK: - SFTPFileAttributes helpers

private extension SFTPFileAttributes {
    var isDirectory: Bool {
        guard let perms = permissions else { return false }
        return (perms & 0o170000) == 0o040000
    }

    var isSymlink: Bool {
        guard let perms = permissions else { return false }
        return (perms & 0o170000) == 0o120000
    }

    var modifiedDate: Date? {
        accessModificationTime?.modificationTime
    }
}
