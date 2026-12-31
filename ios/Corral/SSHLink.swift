import CorralWire
import CryptoKit
import CryptoTokenKit
import Foundation
import LocalAuthentication
import Network
import NIOCore
import NIOSSH
import NIOTransportServices
import Synchronization

/// One SSH connection to a machine, carrying `corral-server stdio` (the phone's authorized_keys line
/// forces that command, whatever is asked for). Host keys must match the pairing code's fingerprints:
/// nothing is ever trusted on first use.
nonisolated final class SSHLink: @unchecked Sendable {
    enum LinkError: LocalizedError {
        case unknownHostKey(String), noPinnedKeys, unreachable(String), refused
        /// Next to its address.
        var short: String {
            switch self {
            case .unknownHostKey, .noPinnedKeys: "Other host key"
            case .unreachable: "No answer"
            case .refused: "Refused"
            }
        }
        var errorDescription: String? {
            switch self {
            case .unknownHostKey(let fp): "This machine’s host key (\(fp)) isn’t the one that was paired, so Corral won’t connect. Pair again if you reinstalled it."
            case .noPinnedKeys: "The pairing code has no host key for this machine. Pair again on your Mac."
            case .unreachable: "Can’t reach it. Check that Tailscale is on (or you’re on the same network) and the Mac is awake."
            case .refused: "This iPhone’s key isn’t accepted there anymore. Renew it in Corral on your Mac (Settings › Mobile)."
            }
        }
    }

    /// Login and the session channel must be up within this (the wire's hello has its own timeout).
    static let setupLimit: TimeAmount = .seconds(15)

    private let channel: Channel
    private let session: Channel
    private let unread: Unread
    /// What the server prints, in order; ends when the connection does.
    let bytes: AsyncStream<Data>

    private init(channel: Channel, session: Channel, bytes: AsyncStream<Data>, unread: Unread) {
        self.channel = channel
        self.session = session
        self.bytes = bytes
        self.unread = unread
    }

    /// Tries the user's `own` addresses in order, then the Mac's (Tailscale ones first, then its name on the local network).
    /// `report` answers whether the link is still wanted: no further address is tried once it isn't.
    static func open(to machine: PairingInfo.Machine, own: [String] = [], key: NIOSSHPrivateKey,
                     report: @escaping @MainActor (String, AddressTry) -> Bool = { _, _ in true }) async throws -> SSHLink {
        guard !machine.hostKeys.isEmpty else { throw LinkError.noPinnedKeys }
        var last: Error = LinkError.unreachable("no address")
        for address in own + machine.addresses(besides: own) {
            guard await report(address, .trying) else { throw CancellationError() }
            do {
                let link = try await open(address: address, machine: machine, key: key)
                _ = await report(address, .connected)
                return link
            } catch let e as LinkError {
                _ = await report(address, .failed(e.short))
                // Another machine may go by that name here, or be where the user's own address leads.
                guard own.contains(address) || machine.isMac && isLocalName(address) else { throw e }
                // The right machine, at an address the Mac lists: another one gets the same answer.
                if case .refused = e, !isLocalName(address), machine.addresses.contains(where: { $0.lowercased() == address.lowercased() }) { throw e }
                last = e
            } catch {
                _ = await report(address, .failed(LinkError.unreachable("").short))
                last = error
            }
        }
        throw (last as? LinkError) ?? LinkError.unreachable(last.localizedDescription)
    }

    static func isLocalName(_ address: String) -> Bool { address.lowercased().hasSuffix(".local") }

    private static func open(address: String, machine: PairingInfo.Machine, key: NIOSSHPrivateKey) async throws -> SSHLink {
        let pins = PinnedHostKeys(fingerprints: Set(machine.hostKeys))
        let auth = KeyAuth(user: machine.user, key: key)
        // The Mac lists its addresses after its name; a server saved by such a name has only that.
        let isName = machine.isMac && isLocalName(address)
        let channel = try await NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton)
            // A name is found at once, or not here.
            .connectTimeout(.seconds(isName ? 3 : 6))
            .configureNWParameters { parameters in
                // Over a public IPv6 address the Mac wouldn't take it for one of its own network (`from=`).
                guard isName else { return }
                (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
            }
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: pins)),
                        allocator: channel.allocator, inboundChildChannelInitializer: nil), CloseOnError())
                }
            }
            .connect(host: address, port: machine.port).get()
        let (bytes, sink) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        let unread = Unread()
        channel.closeFuture.whenComplete { _ in sink.finish() }
        let deadline = channel.eventLoop.scheduleTask(in: setupLimit) { channel.close(promise: nil) }
        do {
            let promise = channel.eventLoop.makePromise(of: Channel.self)
            try await channel.eventLoop.submit {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(promise, channelType: .session) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(StdioHandler(sink: sink, unread: unread))
                    }
                }
            }.get()
            let session = try await promise.futureResult.get()
            try await session.triggerUserOutboundEvent(
                SSHChannelRequestEvent.ExecRequest(command: Self.command, wantReply: false)).get()
            deadline.cancel()
            return SSHLink(channel: channel, session: session, bytes: bytes, unread: unread)
        } catch {
            deadline.cancel()
            channel.close(promise: nil)
            if let e = pins.rejected { throw LinkError.unknownHostKey(e) }
            if auth.refused { throw LinkError.refused }
            throw error
        }
    }

    /// Runs nothing anywhere: only the forced command of this phone's authorized_keys line (restricted,
    /// approve-only, expiring) gets this key a session. Where sshd ignores that line (Tailscale SSH), the
    /// connection ends instead of running an unrestricted server.
    static let command = "corral-iphone-needs-its-authorized-keys-line"

    func write(_ data: Data) {
        let session = session
        session.eventLoop.execute {
            var buffer = session.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            session.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
        }
    }

    func close() { channel.close(promise: nil) }

    /// The app took a chunk. Once it took all a read brought (one read hands over everything NIOSSH
    /// holds and reopens the window for it), the next read goes out: a flooding session fills the SSH
    /// window and the server's backlog limit applies instead of the phone's memory.
    func readMore() {
        guard unread.count.wrappingSubtract(1, ordering: .relaxed).newValue <= 0 else { return }
        let session = session
        session.eventLoop.execute { session.read() }
    }

    deinit { channel.close(promise: nil) }
}

extension SSHLink {
    /// Plain words for what stopped a connect.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        // The Enclave's own refusals read like Face ID's.
        if ns.domain == TKErrorDomain, [TKError.Code.canceledByUser, .authenticationFailed, .authenticationNeeded].map(\.rawValue).contains(ns.code)
            || ns.domain == NSOSStatusErrorDomain && [Int(errSecUserCanceled), Int(errSecAuthFailed), Int(errSecInteractionNotAllowed)].contains(ns.code) {
            return "Locked. Tap Try Again to unlock."
        }
        if let la = error as? LAError {
            switch la.code {
            case .userCancel, .appCancel, .systemCancel: return "Locked. Tap Try Again to unlock."
            case .passcodeNotSet: return "Corral needs a passcode on this iPhone to protect its key. Set one in Settings."
            default: return "Couldn’t confirm it’s you. Tap Try Again."
            }
        }
        if error is SSHLink.LinkError || error is PhoneIdentity.IdentityError || error is WireClient.ServerError
            || error is WireClient.Closed { return error.localizedDescription }
        // The key itself (Secure Enclave, keychain), not the network.
        if error is CryptoKitError || ns.domain == NSOSStatusErrorDomain || ns.domain == TKErrorDomain {
            return "This iPhone couldn’t use its key. Tap Try Again; if it keeps failing, forget every machine here and pair again for a new key."
        }
        return SSHLink.LinkError.unreachable("").localizedDescription
    }
}

nonisolated private final class PinnedHostKeys: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let fingerprints: Set<String>
    var rejected: String?
    init(fingerprints: Set<String>) { self.fingerprints = fingerprints }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let fp = SSHFingerprint.of(String(openSSHPublicKey: hostKey))
        if let fp, fingerprints.contains(fp) {
            validationCompletePromise.succeed(())
        } else {
            rejected = fp ?? "unreadable"
            validationCompletePromise.fail(SSHLink.LinkError.unknownHostKey(fp ?? "unreadable"))
        }
    }
}

nonisolated private final class KeyAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    let user: String
    let key: NIOSSHPrivateKey
    var offered = false
    var refused = false
    init(user: String, key: NIOSSHPrivateKey) { self.user = user; self.key = key }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        // Failing (not nil) ends the connection now; nil would leave it waiting for the server's timeout.
        guard !offered, availableMethods.contains(.publicKey) else {
            refused = true
            return nextChallengePromise.fail(SSHLink.LinkError.refused)
        }
        offered = true
        nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

/// Chunks in the stream the app hasn't taken yet.
nonisolated private final class Unread: Sendable {
    let count = Atomic<Int>(0)
}

/// The session channel's bytes, into the link's stream (the event loop keeps them in order).
nonisolated private final class StdioHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    let sink: AsyncStream<Data>.Continuation
    let unread: Unread
    init(sink: AsyncStream<Data>.Continuation, unread: Unread) {
        self.sink = sink
        self.unread = unread
    }

    private func yield(_ data: Data) {
        unread.count.wrappingAdd(1, ordering: .relaxed)
        sink.yield(data)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
        _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
    }

    func channelActive(context: ChannelHandlerContext) {
        context.read()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        // stderr isn't shown: an empty chunk lets the app's read ask for more (a server can't flood past it).
        guard message.type == .channel, case .byteBuffer(let buffer) = message.data else {
            yield(Data())
            return
        }
        yield(Data(buffer.readableBytesView))
    }

    func channelInactive(context: ChannelHandlerContext) {
        sink.finish()
        context.fireChannelInactive()
    }
}

/// A rejected host key or login surfaces as an error on the connection; without this it would sit
/// open until the server's login timeout.
nonisolated private final class CloseOnError: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}
