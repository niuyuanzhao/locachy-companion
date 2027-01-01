// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Network
import Security
import Darwin

enum PSKDerivation {
    static let nonceBytes = 16
    static let tagBytes = 8

    static func pairedIdentity(psk: Data, role: SessionRole = .display) throws -> String {
        var nonce = Data(count: nonceBytes)
        let status = nonce.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw SenderError("Could not generate a fresh PSK identity (OSStatus \(status))")
        }
        let mac = authenticate(psk: psk, label: "locachy-extdisplay-identity", nonce: nonce)
        return role.identityPrefix + Wire.hex(nonce + Data(mac.prefix(16)))
    }

    static func discoveryTag(psk: Data, nonce: Data) -> Data {
        Data(authenticate(psk: psk, label: "locachy-extdisplay-tag", nonce: nonce).prefix(tagBytes))
    }

    private static func authenticate(psk: Data, label: String, nonce: Data) -> HMAC<SHA256>.MAC {
        HMAC<SHA256>.authenticationCode(for: Data(label.utf8) + nonce, using: SymmetricKey(data: psk))
    }
}

enum LinkKind: String {
    case cable, lan

    var label: String { self == .cable ? "cable" : "network" }
}

struct ReceiverEndpoint {
    let host: String
    let port: UInt16
    let interface: String
    let interfaceIndex: UInt32
    let kind: LinkKind

    init(host: String, port: UInt16, interface: String, kind: LinkKind = .cable) throws {
        let index = if_nametoindex(interface)
        guard port > 0, !interface.isEmpty, index != 0 else { throw SenderError("Invalid dedicated interface or port") }
        interfaceIndex = index
        // Never DNS-resolve a name or route to a non-link-local network.
        let parts = host.split(separator: "%", omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty, parts.count <= 2,
              parts.count == 1 || String(parts[1]) == interface else { throw SenderError("Address zone must match the selected interface") }
        let bare = String(first)
        var v4 = in_addr(), v6 = in6_addr()
        let is4 = bare.withCString { inet_pton(AF_INET, $0, &v4) } == 1
        let is6 = bare.withCString { inet_pton(AF_INET6, $0, &v6) } == 1
        if is6 {
            guard withUnsafeBytes(of: v6, { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 }) else {
                throw SenderError("Only link-local addresses are accepted")
            }
        } else if kind == .cable && is4 {
            guard withUnsafeBytes(of: v4.s_addr, { $0[0] == 169 && $0[1] == 254 }) else {
                throw SenderError("Only link-local addresses are accepted")
            }
        } else {
            throw SenderError(kind == .lan ? "A numeric IPv6 link-local address is required for LAN" : "A numeric link-local address is required")
        }
        self.host = bare + "%" + interface
        self.port = port
        self.interface = interface
        self.kind = kind
    }
}

private func dispatchBytes(_ data: Data) -> dispatch_data_t {
    // DispatchData copies bytes here. The TLS implementation owns that copy
    // until its options and connection are released; no secret is persisted.
    let copied = data.withUnsafeBytes { DispatchData(bytes: $0) }
    return copied as __DispatchData
}

final class SecureTransport {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "locachy.sender.transport", qos: .userInteractive)
    private let sendLock = NSLock()
    private var reader: FrameReader
    private var timer: DispatchSourceTimer?
    private var unviableDeadline: DispatchWorkItem?
    private var phaseStartedAt = ProcessInfo.processInfo.systemUptime
    private var lastReceived = ProcessInfo.processInfo.systemUptime
    private var lastPingSent = 0.0
    private var session: ReceiverSession
    private let role: SessionRole
    private let storedHostID: String?
    private let link: LinkKind
    let medium: String // For the log.
    private var ready = false
    private var ended: Bool { connection == nil }
    private var queuedVideo = 0
    private var queuedControl = 0
    // More waiting control messages than this mean that the peer has stalled.
    private static let maxQueuedControl = 64
    var canAcceptVideo: Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        return queuedVideo < 2
    }
    private var _onVideoDrained: (() -> Void)?
    var onVideoDrained: (() -> Void)? {
        get {
            sendLock.lock()
            defer { sendLock.unlock() }
            return _onVideoDrained
        }
        set {
            sendLock.lock()
            _onVideoDrained = newValue
            sendLock.unlock()
        }
    }
    // Called on the transport queue for each frameShown; a throw closes the session.
    private var _onFrameShown: (() throws -> Void)?
    var onFrameShown: (() throws -> Void)? {
        get {
            sendLock.lock()
            defer { sendLock.unlock() }
            return _onFrameShown
        }
        set {
            sendLock.lock()
            _onFrameShown = newValue
            sendLock.unlock()
        }
    }
    var onControl: ((ReceiverSession.Event, [String: Any]) -> Void)?
    var onReleasing: (() -> Void)?
    // A view, on the transport queue: held (with the name of the computer that
    // sees the screen, if it is told), granted (send hello now, nothing before),
    // then every message of the receiver. A refusal and its "closing" end it
    // with a reason that ViewRefusal(endReason:) recognizes.
    var onHeld: ((String) -> Void)?
    var onViewing: (() -> Void)?
    var onControl2: (([String: Any]) -> Void)?
    var onVideo: ((Data) -> Void)?
    // Update control has no stream and does not share view callbacks.
    var onUpdate: ((ReceiverSession.UpdateEvent, Data) throws -> Void)?
    private var updateRefusal: UpdateRefusal?
    // The reason, whether the credential was refused, and why to dial again.
    var onEnd: ((String, Bool, ReceiverSession.Redial?) -> Void)?

    // Both links and the loopback interoperability test use this TLS profile.
    static func tlsOptions(key: Data, identity: String, queue: DispatchQueue) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        // TLS 1.2 ECDHE-PSK: the Apple client cannot complete external TLS 1.3
        // PSK (verified against OpenSSL; see README). The append below is not
        // an allow-list (Network.framework still offers its other PSK suites),
        // so profileOK checks the negotiated suite before any application byte;
        // no certificate path exists.
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: Wire.pskSuite)!)
        sec_protocol_options_add_tls_application_protocol(options, Wire.alpn)
        sec_protocol_options_add_pre_shared_key(options, dispatchBytes(key), dispatchBytes(Data(identity.utf8)))
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        // No application data before the handshake is complete and checked.
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        // TLS 1.2 renegotiation defaults to enabled in Network.framework.
        sec_protocol_options_set_tls_renegotiation_enabled(options, false)
        // PSK is the only authentication method; never accept a certificate.
        sec_protocol_options_set_verify_block(options, { _, _, completion in completion(false) }, queue)
        return tls
    }

    static func profileOK(_ connection: NWConnection) -> Bool {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return false }
        let m = metadata.securityProtocolMetadata
        return sec_protocol_metadata_get_negotiated_tls_protocol_version(m) == .TLSv12
            && sec_protocol_metadata_get_negotiated_tls_ciphersuite(m).rawValue == Wire.pskSuite
            && negotiatedProtocol(m) == Wire.alpn
    }

    // The cable profile: TLS above, Nagle off, bounded connect, and no path
    // other than the one named interface. Wi-Fi, cellular and loopback are
    // prohibited outright so a missing cable can never fall back to them.
    static func cableParameters(key: Data, identity: String, queue: DispatchQueue, interface: NWInterface) -> NWParameters {
        let parameters = linkParameters(tls: tlsOptions(key: key, identity: identity, queue: queue))
        parameters.requiredInterface = interface
        parameters.prohibitedInterfaceTypes = [.wifi, .cellular, .loopback]
        return parameters
    }

    private static let lanProhibitedTypes: [NWInterface.InterfaceType] = [.cellular, .loopback, .other]

    // The base policy can be inspected without a live Wi-Fi or Ethernet interface.
    static func lanParameters(key: Data, identity: String, queue: DispatchQueue) -> NWParameters {
        lanPolicy(linkParameters(tls: tlsOptions(key: key, identity: identity, queue: queue)))
    }

    // Pairing by code: the same LAN path policy over plain TCP. Its frames are
    // cleartext until SPAKE2+ yields the keys that seal both boxes.
    static func pairingParameters() -> NWParameters {
        lanPolicy(linkParameters(tls: nil))
    }

    static func bindLAN(_ parameters: NWParameters, to interface: NWInterface) throws -> NWParameters {
        // Network.framework classifies tunnel interfaces such as utun as .other.
        guard interface.type == .wifi || interface.type == .wiredEthernet else {
            throw SenderError("LAN requires a Wi-Fi or wired Ethernet interface; VPN and other paths are not allowed")
        }
        parameters.requiredInterface = interface
        return parameters
    }

    private static func lanPolicy(_ parameters: NWParameters) -> NWParameters {
        parameters.prohibitedInterfaceTypes = lanProhibitedTypes
        parameters.includePeerToPeer = false
        parameters.multipathServiceType = .disabled
        return parameters
    }

    private static func linkParameters(tls: NWProtocolTLS.Options?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        tcp.connectionDropTime = 8
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.prohibitExpensivePaths = true
        parameters.allowLocalEndpointReuse = false
        return parameters
    }

    // Distinguishes genuine TLS handshake / PSK authentication rejections from
    // transport-level link drops (e.g. cable unplug mid-handshake producing
    // errSSLTransportReset, errSSLClosedAbort, errSSLNetworkTimeout).
    // Pre-ready TLS errors keep their original meaning (PSK or profile rejection)
    // except transport-level codes, which mean the cable or path went away.
    static func isAuthFailure(tlsStatus: OSStatus) -> Bool {
        switch tlsStatus {
        case errSSLTransportReset, errSSLNetworkTimeout, errSSLClosedAbort,
             errSSLClosedGraceful, errSSLClosedNoNotify, errSSLConnectionRefused,
             errSSLWouldBlock:
            return false
        default:
            return true
        }
    }

    // NWPathMonitor.availableInterfaces omits link-local-only Thunderbolt
    // bridges (bridge0 has no default route while Wi-Fi/Ethernet is active).
    // IPv6Address/IPv4Address("addr%iface").interface constructs the exact
    // kernel-scoped NWInterface directly from the validated interface name.
    init(endpoint: ReceiverEndpoint, key: Data, identity: String, storedHostID: String?,
         role: SessionRole = .display) throws {
        guard key.count == PairingCode.bytes else { throw SenderError("Pairing code must be 16 bytes") }
        guard !identity.isEmpty, identity.utf8.count <= 128 else { throw SenderError("Invalid PSK identity") }
        guard endpoint.kind == .cable || storedHostID != nil else { throw SenderError("LAN requires a stored receiver credential") }
        // The cable's session code has no identity that asks for a view.
        guard role != .view || (storedHostID != nil && identity.hasPrefix(role.identityPrefix)) else {
            throw SenderError("A receiver shows its screen only to a paired Mac")
        }
        guard role != .update || (storedHostID != nil && identity.hasPrefix("u")) else {
            throw SenderError("Update control requires a paired Mac with an update identity")
        }
        guard role != .pairing || storedHostID == nil else { throw SenderError("This receiver is already paired") }
        self.role = role
        session = ReceiverSession(role: role)
        reader = FrameReader(limit: role == .view ? Wire.maxFrame : Wire.maxControl)
        self.storedHostID = storedHostID
        link = endpoint.kind
        let (host, selected) = try Self.scoped(endpoint)
        medium = link == .cable ? "Thunderbolt" : selected.type == .wifi ? "Wi-Fi" : "Ethernet"
        let parameters = link == .cable
            ? Self.cableParameters(key: key, identity: identity, queue: queue, interface: selected)
            : try Self.bindLAN(Self.lanParameters(key: key, identity: identity, queue: queue), to: selected)
        connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: endpoint.port)!, using: parameters)
    }

    // The receiver address bound to the exact kernel-scoped interface it was discovered on.
    static func scoped(_ endpoint: ReceiverEndpoint) throws -> (host: NWEndpoint.Host, interface: NWInterface) {
        let host: NWEndpoint.Host
        let scoped: NWInterface?
        if let v6 = IPv6Address(endpoint.host) {
            host = .ipv6(v6); scoped = v6.interface
        } else if endpoint.kind == .cable, let v4 = IPv4Address(endpoint.host) {
            host = .ipv4(v4); scoped = v4.interface
        } else { throw SenderError("Cannot scope the receiver address to the selected interface") }
        guard let selected = scoped, selected.name == endpoint.interface,
              UInt32(selected.index) == endpoint.interfaceIndex,
              if_nametoindex(endpoint.interface) == endpoint.interfaceIndex else {
            throw SenderError("Selected interface changed or is unavailable; discover the receiver again")
        }
        return (host, selected)
    }

    private static func lanPathAllowed(_ connection: NWConnection, path: NWPath?) -> Bool {
        guard let selected = connection.parameters.requiredInterface, let path, path.status == .satisfied,
              !path.isExpensive, path.usesInterfaceType(selected.type),
              path.availableInterfaces.contains(where: { $0.index == selected.index && $0.name == selected.name }) else { return false }
        return !lanProhibitedTypes.contains(where: path.usesInterfaceType)
    }

    func start() {
        queue.async { [weak self] in
            guard let self, let connection = self.connection else { return }
            self.phaseStartedAt = ProcessInfo.processInfo.systemUptime
            connection.viabilityUpdateHandler = { [weak self] isViable in
                guard let self, !self.ended, self.ready else { return }
                if isViable {
                    self.unviableDeadline?.cancel()
                    self.unviableDeadline = nil
                    return
                }
                // Probe an active stream, but never send a ping before hello.
                if self.session.keepsAlive { self.sendObject(["type": "ping"]) }
                guard self.unviableDeadline == nil else { return }
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.ended else { return }
                    self.finish("\(self.role.label) link lost (\(self.link.label) path unviable)", force: true)
                }
                self.unviableDeadline = work
                self.queue.asyncAfter(deadline: .now() + 1.5, execute: work)
            }
            if self.link == .lan {
                connection.pathUpdateHandler = { [weak self, weak connection] path in
                    guard let self, let connection, !self.ended, self.ready, path.status == .satisfied else { return }
                    if !Self.lanPathAllowed(connection, path: path) {
                        self.finish("LAN path no longer matches the resolved Wi-Fi or Ethernet interface", force: true)
                    }
                }
            }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.ended else { return }
                switch state {
                case .ready:
                    guard Self.profileOK(connection) else { self.finish("TLS profile negotiation failed", authFailed: true, force: true); return }
                    guard self.link == .cable || Self.lanPathAllowed(connection, path: connection.currentPath) else {
                        self.finish("LAN path does not match the resolved Wi-Fi or Ethernet interface", force: true)
                        return
                    }
                    self.ready = true
                    self.phaseStartedAt = ProcessInfo.processInfo.systemUptime
                    self.receive()
                case .waiting(let error), .failed(let error):
                    let isTLSAuthFailure: Bool
                    if case .tls(let status) = error, !self.ready {
                        isTLSAuthFailure = Self.isAuthFailure(tlsStatus: status)
                    } else {
                        isTLSAuthFailure = false
                    }
                    let check = self.link == .cable ? "the cable and receiver credential" : "the selected interface and stored receiver credential"
                    self.finish("Receiver connection failed: \(error). Check \(check) and Local Network permission",
                                authFailed: isTLSAuthFailure, force: true)
                case .cancelled:
                    self.finish("Connection closed")
                default: break
                }
            }
            connection.start(queue: self.queue)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self, !self.ended else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = now - self.phaseStartedAt
                switch self.session {
                case .greeting, .asking(held: false), .askingUpdate:
                    if !self.ready && elapsed >= 10 {
                        self.finish(String(format: "Receiver handshake timed out (%.1fs)", elapsed), force: true)
                    } else if self.ready && elapsed >= 6 {
                        let expected = self.role == .update ? "grant or refuse update control"
                            : self.role == .view ? "answer the request to see its screen" : "send hello or held"
                        self.finish("Receiver did not \(expected) within 6 seconds", force: true)
                    }
                case .active, .viewing(streaming: true):
                    let age = now - self.lastReceived
                    if age >= 6 {
                        self.finish(String(format: "\(self.role.label) session timed out (no peer data for %.1fs)", age), force: true)
                    } else if now - self.lastPingSent >= 2 {
                        self.lastPingSent = now
                        self.sendObject(["type": "ping"])
                    }
                case .releasing where elapsed >= 6:
                    self.finish("Timed out waiting for the receiver to close after release", force: true)
                case .ended where elapsed >= 6:
                    if let refusal = self.updateRefusal { self.finish(refusal.detail, force: true) }
                default: break // A held connection or a view being started relies on TCP keepalive alone.
                }
            }
            self.timer = timer
            timer.resume()
        }
    }

    static func negotiatedProtocol(_ metadata: sec_protocol_metadata_t) -> String? {
        if #available(macOS 15.5, *) {
            guard let copied = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return nil }
            defer { free(UnsafeMutableRawPointer(mutating: copied)) }
            return String(cString: copied)
        }
        guard let name = sec_protocol_metadata_get_negotiated_protocol(metadata) else { return nil }
        return String(cString: name)
    }

    // Control messages are read as they arrive. In a view a read ends with the
    // header or the payload, so a picture that fits one read is handed on as
    // Network.framework delivers it. A bigger one is read in parts, so a slow
    // link still shows that the peer is alive.
    private static let viewPart = 256 * 1024
    private var readLengths: (least: Int, most: Int) {
        role == .view ? (min(reader.missing, Self.viewPart), reader.missing) : (1, 65536)
    }

    private func receive() {
        let (least, most) = readLengths
        connection?.receive(minimumIncompleteLength: least, maximumLength: most) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            do {
                if let data, !data.isEmpty {
                    self.lastReceived = ProcessInfo.processInfo.systemUptime
                    self.unviableDeadline?.cancel()
                    self.unviableDeadline = nil
                    try self.reader.feed(data) { try self.received($0) }
                }
                guard !self.ended else { return }
                guard error != nil || complete else { self.receive(); return }
                if case .releasing = self.session {
                    // The receiver may drop a partial outbound frame on release.
                    // A send error is still reported by the release completion.
                    self.advanceRelease(.peerClosed)
                } else if let error {
                    self.finish("\(self.role.label) disconnected (\(self.link.label): \(error))", force: true)
                } else {
                    self.finish("\(self.role.label) disconnected (\(self.link.label): peer closed)")
                }
            } catch { self.finish("Invalid control stream: \(error)", force: true) }
        }
    }

    private func received(_ payload: Data) throws {
        guard !ended else { return }
        if case .viewing = session, !Wire.isControl(payload) { onVideo?(payload); return }
        let object = try Wire.object(payload)
        if role == .update {
            let event = try session.receiveUpdate(object)
            switch event {
            case .refused(.closing):
                if updateRefusal == nil { try onUpdate?(event, payload) }
                finish((updateRefusal ?? .closing).detail)
            case .refused(let refusal):
                // The host sends refusal and then closes; keep its reason if EOF wins.
                updateRefusal = refusal
                phaseStartedAt = lastReceived
                try onUpdate?(event, payload)
            case .ignore:
                if let refusal = updateRefusal, object.count == 1, object["type"] as? String == "closing" {
                    finish(refusal.detail)
                }
            case .accepted:
                // After the lobby the host pushes state. No periodic application wakeup.
                timer?.cancel(); timer = nil
                try onUpdate?(event, payload)
            case .state, .log, .reloading: try onUpdate?(event, payload)
            }
            return
        }
        let event = try session.receive(object, storedHostID: storedHostID, role: role)
        switch event {
        case .start:
            lastPingSent = lastReceived
            onControl?(event, object)
        case .redial(let redial):
            finish(redial.detail, redial: redial)
        case .frameShown:
            guard let shown = onFrameShown else { throw SenderError("Receiver sent frameShown before any video frame") }
            try shown()
        case .held(let showing) where role == .view: onHeld?(showing)
        case .viewing: onViewing?()
        case .refused(let refusal): finish(refusal.endReason)
        case .ignore: break
        case .control, .viewControl:
            switch object["type"] as? String {
            // Answered here, so work on the main thread never stalls the keepalive.
            case "ping": sendPong(object)
            case "pong": break
            default: if event == .viewControl { onControl2?(object) } else { onControl?(event, object) }
            }
        default: onControl?(event, object)
        }
    }

    private func sendPong(_ ping: [String: Any]) {
        var pong: [String: Any] = ["type": "pong", "mt": Int(Date().timeIntervalSince1970 * 1000)]
        if ping["t"] != nil, let time = try? Wire.integer(ping, "t", 0...Int.max) { pong["t"] = time }
        sendObject(pong)
    }

    func sendLobby(_ command: LobbyCommand) { sendControl({ command.payload }, lobby: command) }

    private func advanceRelease(_ progress: ReceiverSession.ReleaseProgress) {
        if let redial = session.releaseProgress(progress) { finish(redial.detail, redial: redial) }
    }

    func sendObject(_ object: [String: Any]) { sendControl({ try Wire.json(object) }, lobby: nil) }

    // For pointer and motion, which the caller can put together while the link
    // is slow: false, and nothing queued, once half the control queue waits, so
    // a fast mouse never ends the session.
    @discardableResult
    func sendDroppable(_ object: [String: Any]) -> Bool {
        let room = sendLock.withLock { queuedControl < Self.maxQueuedControl / 2 }
        if room { sendObject(object) }
        return room
    }

    private func sendControl(_ payload: () throws -> Data, lobby: LobbyCommand?) {
        do { _ = try send(try payload(), video: false, lobby: lobby) }
        catch { stop("Control message could not be sent: \(error)") }
    }
    @discardableResult
    func sendVideo(_ data: Data) throws -> Bool { try send(data, video: true) }
    private func send(_ payload: Data, video: Bool, lobby: LobbyCommand? = nil) throws -> Bool {
        let framed = try Wire.frame(payload)
        sendLock.lock()
        if video && queuedVideo >= 32 {
            sendLock.unlock()
            return false
        }
        if !video && queuedControl >= Self.maxQueuedControl {
            sendLock.unlock()
            stop("Peer is not consuming the stream")
            return false
        }
        if video { queuedVideo += 1 } else { queuedControl += 1 }
        sendLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            guard self.ready, !self.ended, let connection = self.connection,
                  lobby.map({ self.session.send($0) }) ?? self.session.isActive else {
                self.sent(video: video)
                return
            }
            let release = lobby == .release
            if release {
                self.phaseStartedAt = ProcessInfo.processInfo.systemUptime
                self.onReleasing?()
            }
            // A final send closes the write side after the framed release. Do
            // not cancel an outstanding Network.framework send or queue video behind it.
            connection.send(content: framed, contentContext: release ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.sent(video: video, notify: error == nil && self.session.isActive && !self.ended)
                if let error {
                    let action = release ? "Display release" : "\(self.role.label) send over \(self.link.label)"
                    self.finish("\(action) failed (\(error))", force: true)
                } else if release {
                    self.advanceRelease(.sent)
                }
            })
        }
        return true
    }

    private func sent(video: Bool, notify: Bool = false) {
        sendLock.lock()
        if video { queuedVideo -= 1 } else { queuedControl -= 1 }
        let notifyDrain = video && notify && queuedVideo < 2 ? _onVideoDrained : nil
        sendLock.unlock()
        notifyDrain?()
    }

    // Transport queue: this Mac ended the connection, not the receiver or the link.
    private(set) var stoppedHere = false
    func stop(_ reason: String) {
        queue.async {
            if !self.ended { self.stoppedHere = true }
            self.finish(reason)
        }
    }
    private func finish(_ reason: String, authFailed: Bool = false, force: Bool = false,
                        redial: ReceiverSession.Redial? = nil) {
        guard !ended else { return }
        ready = false
        session = .ended
        unviableDeadline?.cancel(); unviableDeadline = nil
        timer?.cancel(); timer = nil
        connection?.viabilityUpdateHandler = nil
        connection?.pathUpdateHandler = nil
        connection?.stateUpdateHandler = nil
        if force {
            connection?.forceCancel()
        } else {
            connection?.cancel()
        }
        connection = nil
        onEnd?(reason, authFailed, redial)
    }
}
