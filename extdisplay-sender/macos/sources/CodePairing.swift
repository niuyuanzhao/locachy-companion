// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation
import Network

// SPAKE2+ prover (RFC 9383, suite P256-SHA256, empty identities) over Botan's
// C FFI. Botan derives w0/w1 with Argon2id (64 MiB, 3 passes, 4 lanes), so
// create a prover off the main thread.
final class Spake2PlusProver {
    // The FFI API that introduced botan_spake2p_* (Botan 3.13).
    private static let ffiAPI: UInt32 = 20260811
    let shareSize: Int
    let confirmationSize: Int
    private var prover: botan_spake2p_prover_t?
    private var rng: botan_rng_t?

    static func requireLibrary() throws {
        guard botan_ffi_supports_api(ffiAPI) == 0 else {
            throw PairingFailure.failed("Pairing by code needs Botan 3.13 or later (SPAKE2+); the loaded Botan is "
                + "\(String(cString: botan_version_string())). Update it with: brew upgrade botan")
        }
    }

    init(code: [UInt8], nonce: Data) throws {
        try Self.requireLibrary()
        var params: botan_spake2p_params_t?
        try Self.check(botan_spake2p_params_init(&params, PairingWire.suite), "parameter setup")
        defer { botan_spake2p_params_destroy(params) }
        var share = 0, confirmation = 0
        try Self.check(botan_spake2p_params_share_size(params, &share), "share size")
        try Self.check(botan_spake2p_params_confirmation_size(params, &confirmation), "confirmation size")
        shareSize = share
        confirmationSize = confirmation

        var password = code.map { CChar(bitPattern: $0) } + [0]
        defer { PairingCode.zero(&password) }
        let salt = [UInt8](nonce)
        let context = [UInt8](PairingWire.context(nonce: nonce))
        var secret = try Self.collect("secret derivation") { sink, view in
            botan_spake2p_derive_secret(params, password, nil, 0, nil, 0, salt, salt.count, sink, view)
        }
        defer { PairingCode.zero(&secret) }
        var made: botan_spake2p_prover_t?
        try Self.check(botan_spake2p_prover_init(&made, params, secret, secret.count, nil, 0, nil, 0,
                                                 context, context.count), "prover setup")
        prover = made
        var random: botan_rng_t?
        try Self.check(botan_rng_init(&random, "system"), "random generator setup")
        rng = random
    }

    deinit {
        if let prover { botan_spake2p_prover_destroy(prover) }
        if let rng { botan_rng_destroy(rng) }
    }

    // shareP, sent in the pair frame.
    func share() throws -> [UInt8] {
        try Self.collect("key share") { sink, view in botan_spake2p_prover_generate_message(prover, rng, sink, view) }
    }

    // Consumes shareV || confirmV and returns confirmP. A bad confirmV means the codes differ.
    func confirm(_ verifierMessage: [UInt8]) throws -> [UInt8] {
        do {
            return try Self.collect("key confirmation") { sink, view in
                botan_spake2p_prover_process_message(prover, rng, verifierMessage, verifierMessage.count, sink, view)
            }
        } catch let error as BotanStatus where error.status == BOTAN_FFI_ERROR_BAD_MAC.rawValue {
            throw PairingFailure.wrongCode
        }
    }

    // K_shared, available after confirm succeeded.
    func sharedSecret() throws -> [UInt8] {
        try Self.collect("shared secret") { sink, view in botan_spake2p_prover_shared_secret(prover, sink, view) }
    }

    private struct BotanStatus: Error, CustomStringConvertible {
        let status: Int32
        let step: String
        var description: String { "Botan SPAKE2+ \(step) failed: \(String(cString: botan_error_description(status)))" }
    }

    private final class Sink { var bytes: [UInt8] = [] }

    private static func check(_ status: Int32, _ step: String) throws {
        guard status == 0 else { throw BotanStatus(status: status, step: step) }
    }

    // Botan hands every output to a view callback; collect it into one buffer.
    private static func collect(_ step: String, _ call: (botan_view_ctx, botan_view_bin_fn) -> Int32) throws -> [UInt8] {
        let sink = Sink()
        let status = call(Unmanaged.passUnretained(sink).toOpaque()) { context, bytes, length in
            guard let context, let bytes else { return -1 }
            Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue().bytes.append(contentsOf: UnsafeBufferPointer(start: bytes, count: length))
            return 0
        }
        guard status == 0 else {
            PairingCode.zero(&sink.bytes)
            throw BotanStatus(status: status, step: step)
        }
        return sink.bytes
    }
}

// Runs one pairing by code against an open window (§8.2): derive, then
// pair -> pair-verify -> pair-confirm -> pair-done on the LAN listener.
final class CodePairingClient {
    private enum Step { case starting, verifying, deciding, finished }
    private let queue = DispatchQueue(label: "locachy.sender.pairing", qos: .userInitiated)
    private let offer: PairingOffer
    private let name: String
    private var code: [UInt8]
    private var step = Step.starting
    private var connection: NWConnection?
    private var reader = FrameReader(limit: PairingWire.maxFrame)
    private var prover: Spake2PlusProver?
    private var replyKey: SymmetricKey?
    private var deadline: DispatchWorkItem?
    private var completion: ((Result<PairingResult, PairingFailure>) -> Void)?

    init(offer: PairingOffer, code: [UInt8], name: String) {
        self.offer = offer
        self.code = code
        self.name = name
    }

    deinit { PairingCode.zero(&code) }

    // The completion runs once, on the main queue.
    func start(_ completion: @escaping (Result<PairingResult, PairingFailure>) -> Void) {
        queue.async { [self] in
            self.completion = completion
            do {
                let prover = try Spake2PlusProver(code: code, nonce: offer.nonce)
                PairingCode.zero(&code)
                let first = try PairingWire.pairFrame(nonce: offer.nonce, share: Data(try prover.share()))
                let endpoint = try ReceiverEndpoint(host: offer.address, port: DiscoveryProfile.port,
                                                    interface: offer.link.name, kind: .lan)
                guard endpoint.interfaceIndex == offer.link.index else {
                    throw PairingFailure.failed("The network interface changed; wait until the receiver is found again")
                }
                try LinkInterfaces.require(endpoint)
                let (host, interface) = try SecureTransport.scoped(endpoint)
                let parameters = try SecureTransport.bindLAN(SecureTransport.pairingParameters(), to: interface)
                let connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: endpoint.port)!, using: parameters)
                self.prover = prover
                self.connection = connection
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self, self.step == .starting else { return }
                    switch state {
                    case .ready:
                        self.step = .verifying
                        self.send(first)
                        self.receive()
                    case .waiting(let error), .failed(let error):
                        self.finish(.failure(.failed("Could not reach \(self.offer.receiverName) for pairing: \(error)")))
                    default: break
                    }
                }
                arm(seconds: 20, .failed("\(offer.receiverName) did not answer the pairing request"))
                connection.start(queue: queue)
            } catch {
                finish(.failure(Self.failure(error)))
            }
        }
    }

    func cancel() { queue.async { self.finish(.failure(.failed("Pairing cancelled"))) } }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, self.step != .finished else { return }
            do {
                if let data, !data.isEmpty {
                    try self.reader.feed(data) { payload in
                        guard self.step != .finished else { return }
                        try self.frame(payload)
                    }
                }
                guard self.step != .finished else { return }
                if let error {
                    self.finish(.failure(.failed("The pairing connection to \(self.offer.receiverName) failed: \(error)")))
                } else if complete {
                    // The receiver closes without a frame when its window ends.
                    self.finish(.failure(.windowClosed))
                } else {
                    self.receive()
                }
            } catch {
                self.finish(.failure(Self.failure(error)))
            }
        }
    }

    private func frame(_ payload: Data) throws {
        switch step {
        case .verifying:
            guard let prover else { throw PairingFailure.failed("Pairing state lost") }
            switch try PairingWire.reply(payload, shareSize: prover.shareSize, confirmSize: prover.confirmationSize) {
            case .refused(let failure):
                throw failure
            case .verify(let share, let confirm):
                let confirmP = try prover.confirm([UInt8](share + confirm))
                var secret = try prover.sharedSecret()
                defer { PairingCode.zero(&secret) }
                let keys = PairingWire.keys(sharedSecret: Data(secret), nonce: offer.nonce)
                replyKey = keys.s2c
                self.prover = nil
                step = .deciding
                // The person at the receiver now confirms this Mac's name.
                arm(seconds: 150, .windowClosed)
                send(try PairingWire.confirmFrame(confirm: Data(confirmP), name: name, key: keys.c2s))
            }
        case .deciding:
            guard let replyKey else { throw PairingFailure.failed("Pairing state lost") }
            switch try PairingWire.outcome(payload, key: replyKey) {
            case .paired(let result): finish(.success(result))
            case .declined: finish(.failure(.refused(receiver: offer.receiverName)))
            }
        case .starting, .finished:
            throw PairingFailure.failed("\(offer.receiverName) sent an unexpected pairing frame")
        }
    }

    private func send(_ frame: Data) {
        connection?.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, let error else { return }
            self.finish(.failure(.failed("Could not send to \(self.offer.receiverName) while pairing: \(error)")))
        })
    }

    private func arm(seconds: Double, _ failure: PairingFailure) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish(.failure(failure)) }
        deadline = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func finish(_ result: Result<PairingResult, PairingFailure>) {
        guard step != .finished else { return }
        step = .finished
        deadline?.cancel(); deadline = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel(); connection = nil
        prover = nil
        replyKey = nil
        PairingCode.zero(&code)
        let completion = self.completion
        self.completion = nil
        DispatchQueue.main.async { completion?(result) }
    }

    private static func failure(_ error: Error) -> PairingFailure {
        error as? PairingFailure ?? .failed(String(describing: error))
    }
}

// `--pair-code -`: find the one open pairing window on the network, pair with
// it, and store the credential like an imported token.
final class CodePairingCommand {
    private let discovery = ReceiverDiscovery()
    private let interface: String?
    private var code: [UInt8]
    private var offers: [PairingOffer] = []
    private var settling = false
    private var settle: DispatchWorkItem?
    private var client: CodePairingClient?

    init(code: [UInt8], interface: String?) {
        self.code = code
        self.interface = interface
    }

    deinit { PairingCode.zero(&code) }

    func run() {
        let links = LinkInterfaces.inspect().lanLinks.filter { interface == nil || $0.name == interface }
        guard !links.isEmpty else {
            return fail("No Wi-Fi or Ethernet interface\(interface.map { " named \($0)" } ?? "") has an IPv6 link-local address")
        }
        discovery.onChange = { [weak self] receivers in
            guard let self, self.client == nil else { return }
            let peers = PeerStore.shared.all()
            // One offer per receiver: its best-ranked endpoint.
            self.offers = ReceiverRouting.preferred(receivers.compactMap { $0.pairingOffer(matching: peers) })
            // Let other windows on the network appear before choosing.
            if !self.offers.isEmpty && !self.settling {
                self.settling = true
                self.choose(after: 1.5)
            }
        }
        discovery.onError = { [weak self] message, isPolicy in
            if isPolicy { self?.fail(message) }
        }
        SenderLog.info("Looking for a receiver with an open pairing window on \(links.map(\.name).joined(separator: ", "))")
        discovery.update(links)
        choose(after: 10)
    }

    private func choose(after seconds: Double) {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.pair() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func pair() {
        guard client == nil else { return }
        guard let offer = offers.first else {
            return fail("No receiver has an open pairing window. Press P on the receiver's setup screen, then try again")
        }
        guard offers.count == 1 else {
            let names = offers.map { "\($0.receiverName) on \($0.link.name)" }.joined(separator: ", ")
            return fail("Several receivers are open for pairing (\(names)); close all but one, or pass --interface")
        }
        discovery.stop()
        SenderLog.info("Pairing with \(offer.receiverName) (name not verified yet); confirm on the receiver")
        let client = CodePairingClient(offer: offer, code: code, name: PeerStore.localName)
        PairingCode.zero(&code)
        self.client = client
        client.start { result in
            switch result {
            case .success(let granted):
                do {
                    let peer = try PeerStore.shared.save(granted)
                    print("Paired with \(granted.name) (host=\(peer.hostID))")
                    exit(0)
                } catch {
                    self.fail("Paired with \(granted.name), but the credential could not be stored: \(error)")
                }
            case .failure(let failure):
                self.fail(failure.description)
            }
        }
    }

    private func fail(_ message: String) {
        fputs("locachy-macos: \(message)\n", stderr)
        exit(1)
    }
}
