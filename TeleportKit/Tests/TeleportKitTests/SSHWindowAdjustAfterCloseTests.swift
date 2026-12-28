import XCTest
import NIOCore
import NIOEmbedded
@testable import NIOSSH

/// Data the server had already sent can still arrive on a channel we have
/// closed. Reading it must not send a window adjust: the vendored NIOSSH
/// traps on one after our CHANNEL_CLOSE, which takes the whole app down.
final class SSHWindowAdjustAfterCloseTests: XCTestCase {

    /// Records what the multiplexer would have put on the connection.
    private final class Recorder: SSHMultiplexerDelegate {
        let embedded = EmbeddedChannel()
        private(set) var sent: [SSHMessage] = []

        var channel: Channel? { embedded }
        var username: String? { nil }
        func writeFromChildChannel(_ message: SSHMessage, _ promise: EventLoopPromise<Void>?) {
            sent.append(message)
            promise?.succeed(())
        }
        func flushFromChildChannel() {}
    }

    private let recorder = Recorder()
    private lazy var multiplexer = SSHChannelMultiplexer(
        delegate: recorder, allocator: ByteBufferAllocator(), childChannelInitializer: nil
    )

    override func setUpWithError() throws {
        // Child channels only activate on an active connection.
        try recorder.embedded.connect(to: .init(unixDomainSocketPath: "/fake")).wait()
    }

    override func tearDown() {
        multiplexer.parentHandlerRemoved()
        _ = try? recorder.embedded.finish()
    }

    /// An open channel that only reads when told to.
    private func openChannel() throws -> Channel {
        var opened: Channel?
        multiplexer.createChildChannel(channelType: .session) { channel, _ in
            opened = channel
            return channel.setOption(ChannelOptions.autoRead, value: false)
        }
        let channel = try XCTUnwrap(opened)
        try multiplexer.receiveMessage(.channelOpenConfirmation(.init(
            recipientChannel: 0, senderChannel: 1, initialWindowSize: 1 << 17, maximumPacketSize: 1 << 15
        )))
        return channel
    }

    /// More than half the 128 KB receive window, so reading it calls for a
    /// window adjust.
    private func receiveMostOfAWindow() throws {
        for _ in 0..<3 {
            try multiplexer.receiveMessage(.channelData(.init(
                recipientChannel: 0, data: ByteBuffer(repeating: 0, count: 32_000)
            )))
        }
    }

    private var windowAdjusts: Int {
        recorder.sent.filter { if case .channelWindowAdjust = $0 { true } else { false } }.count
    }

    func test_readingOnAnOpenChannel_adjustsTheWindow() throws {
        let channel = try openChannel()
        try receiveMostOfAWindow()
        channel.read()
        XCTAssertEqual(windowAdjusts, 1)
    }

    func test_dataArrivingAfterWeClose_isReadWithoutAWindowAdjust() throws {
        let channel = try openChannel()
        channel.close(promise: nil)
        try receiveMostOfAWindow()
        channel.read()
        XCTAssertEqual(windowAdjusts, 0)
    }
}
