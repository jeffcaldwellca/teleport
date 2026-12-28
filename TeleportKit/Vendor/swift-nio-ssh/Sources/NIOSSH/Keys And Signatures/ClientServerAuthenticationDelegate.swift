//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2020 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOCore

/// A ``NIOSSHClientServerAuthenticationDelegate`` is an object that can validate whether
/// a server host key is trusted.
///
/// When an SSH connection is performing key exchange, the SSH server will send over its host
/// key. This should be validated by the client before the connection proceeds. This callback
/// allows clients to perform that validation.
public protocol NIOSSHClientServerAuthenticationDelegate {
    /// Invoked to validate a specific host key. Implementations should succeed the `validationCompletePromise`
    /// if they trust the host key, or fail it if they do not.
    ///
    /// - parameters:
    ///      - hostKey: The host key presented by the server
    ///      - validationCompletePromise: A promise that must be succeeded or failed based on whether the host key is trusted.
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>)
    
    /// Invoked to validate a host certificate. This method is called when the server presents a certificate
    /// instead of a plain host key, and the client has trusted CA keys configured.
    ///
    /// The default implementation calls `validateHostKey` for backward compatibility.
    ///
    /// - parameters:
    ///      - hostKey: The host key presented by the server (which contains a certificate)
    ///      - certifiedKey: The parsed certificate information
    ///      - validationCompletePromise: A promise that must be succeeded or failed based on whether the certificate is trusted.
    func validateHostCertificate(hostKey: NIOSSHPublicKey, certifiedKey: NIOSSHCertifiedPublicKey, validationCompletePromise: EventLoopPromise<Void>)

    // Teleport patch: report the negotiated algorithms.
    /// Invoked with what was negotiated, just before the host key is validated. Happens again on every rekey.
    ///
    /// The default implementation does nothing.
    func negotiatedTransport(_ transport: NIOSSHNegotiatedTransport)
}

// Teleport patch: report the negotiated algorithms.
/// The algorithms client and server settled on in a key exchange, by the names they have on the wire.
public struct NIOSSHNegotiatedTransport: Hashable, Sendable {
    public var keyExchangeAlgorithm: String
    public var hostKeyAlgorithm: String
    public var cipher: String
    /// `nil` if no MAC was negotiated. Ciphers that authenticate by themselves ignore the one that was.
    public var mac: String?
    /// The peer's identification string, e.g. `SSH-2.0-OpenSSH_9.9`.
    public var remoteVersion: String
}

// Provide default implementation for backward compatibility
public extension NIOSSHClientServerAuthenticationDelegate {
    func validateHostCertificate(hostKey: NIOSSHPublicKey, certifiedKey: NIOSSHCertifiedPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        // By default, just call the regular host key validation
        self.validateHostKey(hostKey: hostKey, validationCompletePromise: validationCompletePromise)
    }

    // Teleport patch: report the negotiated algorithms.
    func negotiatedTransport(_ transport: NIOSSHNegotiatedTransport) {}
}
