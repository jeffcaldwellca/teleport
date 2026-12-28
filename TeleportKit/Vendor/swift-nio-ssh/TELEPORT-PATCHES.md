# swift-nio-ssh (Wellz26 fork), vendored

This is the `NIOSSH` library from [Wellz26/swift-nio-ssh](https://github.com/Wellz26/swift-nio-ssh)
0.3.6 (revision `a05e6bbe6b141ee68da3030e00275504c0595d4d`), the fork Citadel
depends on, Apache 2.0 licensed (see LICENSE.txt). `Tests/`, the example
executables, the DocC catalogue and the DocC plugin dependency are left out;
`Package.swift` is trimmed accordingly. The vendored Citadel next door
depends on it by path.

To upgrade, replace `Sources/NIOSSH`, `LICENSE.txt` and `README.md`, keep this
`Package.swift`, and re-apply the patch below. Every patched region is marked
`Teleport patch`.

## Upstream

The partial-success signal is proposed to Apple's repository as
[apple/swift-nio-ssh#258](https://github.com/apple/swift-nio-ssh/pull/258).
Client-side keyboard-interactive is already proposed there by someone else
([#242](https://github.com/apple/swift-nio-ssh/pull/242), tracking
[#136](https://github.com/apple/swift-nio-ssh/issues/136)) and to the fork
Citadel depends on ([Wellz26/swift-nio-ssh#1](https://github.com/Wellz26/swift-nio-ssh/pull/1)),
so this copy's version is not proposed separately; the server side here can
follow #242 as the follow-up its author left open.

## Patch: keyboard-interactive authentication (RFC 4256)

Upstream implements only `publickey`, `password` and (nominally) `hostbased`.
Servers that take passwords through PAM, and two-factor
`AuthenticationMethods` setups, need `keyboard-interactive` (GitHub issue #4).

- `NIOSSHAvailableUserAuthenticationMethods.keyboardInteractive`, read from
  and written to the `keyboard-interactive` method name; included in `.all`.
- `NIOSSHUserAuthenticationOffer.Offer.keyboardInteractive`, carrying
  submethods and a `NIOSSHKeyboardInteractiveResponder` that answers each
  `NIOSSHKeyboardInteractiveChallenge` through an `EventLoopPromise<[String]>`.
- Messages `SSH_MSG_USERAUTH_INFO_REQUEST` (60) and
  `SSH_MSG_USERAUTH_INFO_RESPONSE` (61), and the `keyboard-interactive`
  request body (`SSHMessages.swift`). Number 60 is also
  `SSH_MSG_USERAUTH_PK_OK`; `SSHPacketParser.expectedMethodSpecificMessage`
  says which to parse, set from the method of the request most recently sent
  (`SendsUserAuthMessages.writeUserAuthRequest`).
- Client state machine: a challenge received while a keyboard-interactive
  request is outstanding goes to the offer's responder (kept in a
  `KeyboardInteractiveSlot` shared by copies of the state machine); its
  answers are sent as INFO_RESPONSE and the request stays outstanding. A
  failed responder promise fails the connection.
- The client delegate hears about partial success:
  `nextAuthenticationType(availableMethods:partialSuccess:nextChallengePromise:)`,
  with a default that forwards to the two-argument method.
- Server side: `NIOSSHServerUserAuthenticationDelegate.keyboardInteractiveDelegate`
  (default nil, which refuses the method) and
  `NIOSSHServerKeyboardInteractiveDelegate`, which issues challenges and
  judges responses as `NIOSSHKeyboardInteractiveServerStep`s. Used by the
  test server; Teleport itself is only a client.

Covered by `KeyboardInteractiveMessageTests` (wire format) and
`SFTPClientKeyboardInteractiveTests` (end to end) in TeleportKit's test target.

## Patch: ask before signing (public key queries, RFC 4252 section 7)

Upstream's client signs every public key it offers, straight away. With keys
held by an agent that asks the user before each signature (1Password,
Secretive, `ssh-add -c`), every agent key costs a Touch ID or confirmation
prompt, including the ones the server will turn down.

- `NIOSSHUserAuthenticationOffer.Offer.PrivateKey.queryFirst` (default
  false) and `init(privateKey:queryFirst:)`. Such an offer is first sent
  without a signature.
- Client state machine: the outstanding query is kept in a
  `PublicKeyQuerySlot` shared by copies of the state machine. On
  `SSH_MSG_USERAUTH_PK_OK`, the key signs and the signed request goes out
  while the request stays outstanding; `sendUserAuthRequest` allows that one
  extra request. Only the algorithm in PK_OK is checked against the query:
  our key may be a custom type whose re-encoding needn't match the server's
  byte for byte, and signing proves our key only to the server that asked.
  PK_OK of another algorithm, or with no query out, fails the connection. A FAILURE ends the query as usual, and the
  delegate is asked for the next offer.
- `SSHConnectionStateMachine` passes an incoming PK_OK to
  `AcceptsUserAuthMessages.receiveUserAuthPKOK`.

Teleport offers ssh-agent keys this way (`SFTPClient.buildCredentials`).
Covered by `SFTPClientAgentQueryTests` in TeleportKit's test target, against
OpenSSH's sshd (only the key it accepts is signed with) and against
SwiftNIO SSH's own server.

## Patch: no window adjust after our own close

Backport of [apple/swift-nio-ssh#144](https://github.com/apple/swift-nio-ssh/pull/144)
(0.7.0), which the fork predates. After we send `SSH_MSG_CHANNEL_CLOSE`, data
the server had already sent still arrives. Reading more than half a window of
it made `SSHChildChannel.deliverSingleRead` send a window adjust, which
`ChildChannelStateMachine` treats as a programming error and traps on. Closing
an SFTP channel with reads in flight, as cancelling a large download does,
crashed the app (GitHub issue #6).

- `deliverSingleRead` also checks `state.sentClose` before adjusting the
  window. The data itself is still delivered.

Upstream already has this, so drop the patch when upgrading to a base that
includes 0.7.0.

Covered by `SSHWindowAdjustAfterCloseTests` in TeleportKit's test target.
