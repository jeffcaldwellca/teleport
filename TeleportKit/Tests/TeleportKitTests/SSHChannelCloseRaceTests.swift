import XCTest
import NIOCore
import NIOEmbedded
import NIOSSH

/// Closing an SSH channel doesn't stop data the server already had on the
/// wire. Cancelling a large download closes several channels mid-stream, so
/// that data has to be taken quietly (GitHub issue #6: it crashed the app).
final class SSHChannelCloseRaceTests: XCTestCase {

    private final class AcceptAnyHostKey: NIOSSHClientServerAuthenticationDelegate {
        func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
            validationCompletePromise.succeed(())
        }
    }

    private final class AcceptAnyPassword: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password
        func requestReceived(request: NIOSSHUserAuthenticationRequest,
                             responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            responsePromise.succeed(.success)
        }
    }

    private final class ByteCounter: ChannelInboundHandler {
        typealias InboundIn = SSHChannelData
        var received = 0
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .byteBuffer(let buffer) = unwrapInboundIn(data).data { received += buffer.readableBytes }
        }
    }

    private let loop = EmbeddedEventLoop()
    private lazy var client = EmbeddedChannel(loop: loop)
    private lazy var server = EmbeddedChannel(loop: loop)
    private var serverSide: Channel?

    override func setUpWithError() throws {
        let clientConfiguration = SSHClientConfiguration(
            userAuthDelegate: SimplePasswordDelegate(username: "alice", password: "secret"),
            serverAuthDelegate: AcceptAnyHostKey()
        )
        let serverConfiguration = SSHServerConfiguration(
            hostKeys: [NIOSSHPrivateKey(ed25519Key: .init())], userAuthDelegate: AcceptAnyPassword()
        )
        try client.pipeline.syncOperations.addHandler(NIOSSHHandler(
            role: .client(clientConfiguration), allocator: client.allocator, inboundChildChannelInitializer: nil
        ))
        try server.pipeline.syncOperations.addHandler(NIOSSHHandler(
            role: .server(serverConfiguration), allocator: server.allocator,
            inboundChildChannelInitializer: { [unowned self] channel, _ in
                self.serverSide = channel
                return channel.eventLoop.makeSucceededVoidFuture()
            }
        ))
        let address = try SocketAddress(unixDomainSocketPath: "/fake")
        client.connect(to: address, promise: nil)
        server.connect(to: address, promise: nil)
        try exchange()
    }

    override func tearDown() {
        _ = try? client.finish(acceptAlreadyClosed: true)
        _ = try? server.finish(acceptAlreadyClosed: true)
    }

    /// Carry bytes both ways until neither end has anything more to say.
    private func exchange() throws {
        var moved = true
        while moved {
            moved = try deliver(from: client, to: server)
            moved = try deliver(from: server, to: client) || moved
        }
    }

    private func deliver(from source: EmbeddedChannel, to destination: EmbeddedChannel) throws -> Bool {
        loop.run()
        var moved = false
        while let bytes = try source.readOutbound(as: ByteBuffer.self) {
            try destination.writeInbound(bytes)
            moved = true
        }
        return moved
    }

    func test_dataStillArrivingAfterWeCloseAChannel_isDelivered_andTheConnectionSurvives() throws {
        let ssh = try client.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
        let counter = ByteCounter()
        let opened = loop.makePromise(of: Channel.self)
        ssh.createChannel(opened) { channel, _ in channel.pipeline.addHandler(counter) }
        try exchange()
        let channel = try opened.futureResult.wait()
        let peer = try XCTUnwrap(serverSide)

        // The client closes; before the server hears of it, it sends more
        // than half a receive window, which is when a client normally grants
        // more window.
        channel.close(promise: nil)
        let size = 100_000
        peer.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(repeating: 7, count: size))), promise: nil)
        _ = try deliver(from: server, to: client)
        XCTAssertEqual(counter.received, size)

        // The close completes, and other channels can still be opened.
        try exchange()
        XCTAssertNoThrow(try channel.closeFuture.wait())
        let another = loop.makePromise(of: Channel.self)
        ssh.createChannel(another) { channel, _ in channel.eventLoop.makeSucceededVoidFuture() }
        try exchange()
        XCTAssertTrue(try another.futureResult.wait().isActive)
    }
}
