// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation

struct Options {
    enum Mode {
        case graphical
        case check
        case connect(endpoint: ReceiverEndpoint, hostID: String?)
        case importPeer(token: String?)
        case pairCode(interface: String?)
        case listPeers
        case forgetPeer(hostID: String)
    }

    let mode: Mode

    init(_ arguments: [String]) throws {
        if arguments.isEmpty { mode = .graphical; return }
        if arguments == ["--check"] { mode = .check; return }
        if arguments == ["--list-peers"] { mode = .listPeers; return }
        if arguments.count == 2 && (arguments[0] == "--pair-token" || arguments[0] == "--import-peer") {
            // "-" reads the token from stdin so the long-lived secret never appears in argv.
            mode = .importPeer(token: arguments[1] == "-" ? nil : arguments[1])
            return
        }
        if arguments.first == "--pair-code" {
            // The code is read from stdin only, never from argv.
            guard arguments.count >= 2, arguments[1] == "-" else { throw SenderError(Self.usage) }
            switch Array(arguments.dropFirst(2)) {
            case []: mode = .pairCode(interface: nil)
            case let rest where rest.count == 2 && rest[0] == "--interface" && LinkInterfaces.validName(rest[1]):
                mode = .pairCode(interface: rest[1])
            default: throw SenderError(Self.usage)
            }
            return
        }
        if arguments.count == 2 && arguments[0] == "--forget-peer" {
            mode = .forgetPeer(hostID: arguments[1])
            return
        }
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let name = arguments[index]
            guard ["--interface", "--address", "--port", "--host-id"].contains(name),
                  index + 1 < arguments.count,
                  values[name] == nil else { throw SenderError(Self.usage) }
            values[name] = arguments[index + 1]
            index += 2
        }
        guard let interface = values["--interface"], let address = values["--address"],
              let portText = values["--port"], let port = UInt16(portText)
        else { throw SenderError(Self.usage) }
        let hostID = values["--host-id"]
        if let hostID, !Wire.validHostID(hostID) { throw SenderError("Invalid host identifier") }
        let endpoint = try ReceiverEndpoint(host: address, port: port, interface: interface)
        mode = .connect(endpoint: endpoint, hostID: hostID)
    }

    static let usage = """
    usage: locachy-macos-sender
           locachy-macos-sender --interface IFACE --address LINK_LOCAL --port PORT [--host-id HOSTID]
           (Uses the stored credential for HOSTID, or reads the session code without --host-id.)
           locachy-macos-sender --pair-code - [--interface IFACE]   (8-digit code read from stdin)
           locachy-macos-sender --pair-token -        (token read from stdin)
           locachy-macos-sender --list-peers
           locachy-macos-sender --forget-peer HOSTID
           locachy-macos-sender --check
    No arguments opens automatic cable and LAN discovery and the connection window.
    """
}

@available(macOS 14.0, *)
final class Sender {
    private static let inputTypes: Set<String> = [
        "key", "pointer", "button", "scroll", "cancel", "touch", "tablet", "gesture", "capsLockToggle", "capsLockState"
    ]
    private let endpoint: ReceiverEndpoint
    private let transport: SecureTransport
    private let inputCoordinator: InputCoordinator
    private let storedHostID: String?
    private let captureLock = NSLock()
    private var capture: CaptureSession?
    private var inputCapture: CaptureSession?
    private var startTask: Task<Void, Never>?
    private var finished = false
    var onHeld: ((String) -> Void)?
    // True while a connection on a better link takes this one's place: the
    // receiver ends it, and the display goes on there.
    var isReplaced: (() -> Bool)?
    // A link handoff defers hello delivery until the old session has let the display go.
    var deliverHello: ((@escaping () -> Void) -> Void)?
    var onStarting: ((Panel) -> Void)?
    var onActive: ((Panel) -> Void)?
    var onReleasing: (() -> Void)?
    var onPairGrant: ((String, String, String, String) -> Void)?
    // A cable receiver remembered this session-code sender; store it like a pairing.
    var onRemembered: ((PairingResult) -> Void)?
    // Main queue: the live frame numbers while pictures flow (frameAck receivers).
    var onStats: ((FrameStats) -> Void)?
    var onEnd: ((String, Int32, Bool, ReceiverSession.Redial?) -> Void)?

    convenience init(endpoint: ReceiverEndpoint, peer: StoredPeer) throws {
        self.init(endpoint: endpoint, transport: try SecureTransport(endpoint: endpoint, peer: peer, role: .display),
                  storedHostID: peer.hostID)
    }

    // The cable's one-time session code: for a display, or only to be remembered.
    convenience init(endpoint: ReceiverEndpoint, key: Data, role: SessionRole = .display) throws {
        try LinkInterfaces.require(endpoint)
        self.init(endpoint: endpoint, transport: try SecureTransport(endpoint: endpoint, key: key, identity: Wire.identity,
                                                                    storedHostID: nil, role: role))
    }

    private init(endpoint: ReceiverEndpoint, transport: SecureTransport, storedHostID: String? = nil,
                 inputCoordinator: InputCoordinator = .shared) {
        self.endpoint = endpoint
        self.transport = transport
        self.inputCoordinator = inputCoordinator
        self.storedHostID = storedHostID
        transport.onControl = { [weak self] event, object in
            guard let self else { return }
            switch event {
            case .remember:
                // The person at the receiver decides; this Mac only offers its name.
                self.transport.sendLobby(.rememberName(PeerStore.shared.rememberName))
                return
            case .remembered(let result):
                // The receiver has already saved its side; store ours even if this connection ends now.
                DispatchQueue.main.async { [weak self] in self?.onRemembered?(result) }
                return
            default: break
            }
            if case .control = event, let type = object["type"] as? String {
                if type == "kf" {
                    self.captureLock.lock()
                    let session = self.inputCapture
                    self.captureLock.unlock()
                    session?.requestKeyframe()
                    return
                }
                if Self.inputTypes.contains(type) {
                    self.inputCoordinator.queue.async { [weak self] in self?.handleRemoteInput(object, type: type) }
                    return
                }
            }
            DispatchQueue.main.async { [weak self] in
                if case .start = event, let deliverHello = self?.deliverHello {
                    deliverHello { [weak self] in self?.control(event, object) }
                    return
                }
                self?.control(event, object)
            }
        }
        transport.onReleasing = { [weak self] in
            self?.removeInputCapture()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished else { return }
                self.startTask?.cancel()
                self.onReleasing?()
            }
        }
        transport.onEnd = { [weak self] reason, authFailed, redial in
            self?.removeInputCapture()
            let lost = redial == nil && !authFailed && self?.transport.stoppedHere == false
            DispatchQueue.main.async {
                self?.finish(reason, code: redial == nil ? 1 : 0, authFailed: authFailed, redial: redial, lost: lost)
            }
        }
    }

    func run() {
        SenderLog.info("Connecting to \(endpoint.host):\(endpoint.port) over \(endpoint.interface)")
        transport.start()
    }

    private func handleRemoteInput(_ object: [String: Any], type: String) {
        captureLock.lock()
        let session = inputCapture
        captureLock.unlock()
        guard let session else { return }
        do {
            try session.handleInput(object)
        } catch {
            if type == "key" {
                let code = object["code"].map { "\($0)" } ?? "nil"
                let sym = object["keysym"].map { "\($0)" } ?? "nil"
                SenderLog.info("Ignored unmapped key (code=\(code) keysym=\(sym)): \(error)")
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.finish("Rejected malformed remote input", code: 1)
                }
            }
        }
    }

    private func control(_ event: ReceiverSession.Event, _ object: [String: Any]) {
        guard !finished else { return }
        switch event {
        case .held(let showing): onHeld?(showing)
        case .start(let panel):
            onStarting?(panel)
            if let hostID = panel.hostID,
               let grantIdentity = panel.peerGrantIdentity,
               let grantCode = panel.peerGrantCode {
                onPairGrant?(hostID, panel.displayLabel, grantIdentity, grantCode)
            }
            let acceptedInput = Wire.capabilities + Wire.optionalCapabilities.filter { panel.supportedInput.contains($0) }
            transport.sendObject(["type": "welcome", "locachy": 1, "extended": true, "input": acceptedInput])
            let session = CaptureSession(
                transport: transport,
                panel: panel,
                hostIDOverride: storedHostID,
                inputCoordinator: inputCoordinator,
                onStats: { [weak self] stats in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.finished else { return }
                        self.onStats?(stats)
                    }
                }
            )
            capture = session
            captureLock.lock()
            inputCapture = session
            captureLock.unlock()
            startTask = Task { @MainActor in
                do {
                    try await session.start()
                    if !self.finished, !Task.isCancelled { self.onActive?(panel) }
                } catch {
                    if !Task.isCancelled { self.finish(String(describing: error), code: 1) }
                }
            }
        case .resize: finish("Receiver panel changed; reconnect to resize", code: 0)
        case .control(let panel):
            switch object["type"] as? String {
            case "pairGrant":
                guard let hostID = (object["hostId"] as? String ?? object["hostid"] as? String ?? panel.hostID),
                      Wire.validHostID(hostID),
                      let grantIdentity = (object["peerIdentity"] as? String ?? object["identity"] as? String),
                      PeerStore.validIdentity(grantIdentity),
                      let grantCode = (object["peerKey"] as? String ?? object["peerCode"] as? String ?? object["code"] as? String)
                else { return }
                do {
                    var decoded = try PeerStore.decodePSK(grantCode)
                    decoded.resetBytes(in: 0..<decoded.count)
                    let label = Wire.printableName(object["name"] as? String, fallback: panel.displayLabel)
                    onPairGrant?(hostID, label, grantIdentity, grantCode)
                } catch { finish(String(describing: error), code: 1) }
            case "closing", "sleeping": finish("Receiver ended the session", code: 0)
            default: break
            }
        // Already handled on the transport queue, or of a view.
        case .redial, .remember, .remembered, .frameShown, .viewing, .refused, .viewControl, .ignore: break
        }
    }

    func sendLobby(_ command: LobbyCommand) {
        guard !finished else { return }
        transport.sendLobby(command)
    }

    private func removeInputCapture() {
        captureLock.lock()
        inputCapture = nil
        captureLock.unlock()
    }

    // `returns`: the connection is made again right away, or when its link is back.
    func stop(_ reason: String = "Stopped by the Mac", returns: Bool = false) { finish(reason, code: 0, lost: returns) }
    private func finish(_ reason: String, code: Int32, authFailed: Bool = false, redial: ReceiverSession.Redial? = nil,
                        lost: Bool = false) {
        guard !finished else { return }
        finished = true
        capture?.keepsDisplay = lost || (redial != nil && isReplaced?() == true)
        removeInputCapture()
        // Close the transport immediately so a dead or superseded cable link
        // stops waiting on peer I/O while CaptureSession finishes teardown.
        transport.stop(reason)
        let pendingStart = startTask
        pendingStart?.cancel(); startTask = nil
        Task { @MainActor in
            // Do not let a suspended startCapture create a stream after cleanup.
            await pendingStart?.value
            if let capture = self.capture {
                await capture.stop(reason)
                self.capture = nil
            } else {
                SenderLog.info(reason)
            }
            // The same cleanup serves both GUI retry and the one-shot CLI.
            try? await Task.sleep(for: .milliseconds(250))
            self.onEnd?(reason, code, authFailed, redial)
        }
    }
}

@main
enum SenderMain {
    private static var signals: [DispatchSourceSignal] = []

    static func main() {
        do {
            let options = try Options(Array(CommandLine.arguments.dropFirst()))
            switch options.mode {
            case .check:
                let available = ["CGVirtualDisplay", "CGVirtualDisplayDescriptor", "CGVirtualDisplaySettings", "CGVirtualDisplayMode"]
                    .allSatisfy { NSClassFromString($0) != nil }
                print(available ? "PASS: CGVirtualDisplay classes are present"
                                : "FAIL: CGVirtualDisplay is unavailable on this macOS")
                exit(available ? 0 : 1)
            case .importPeer(let token):
                let rawToken = token ?? (readLine(strippingNewline: true) ?? "")
                let peer = try PeerStore.parsePairingToken(rawToken)
                try PeerStore.shared.save(peer)
                print("Saved pairing credential for \(peer.displayName) (host=\(peer.hostID), identity=\(peer.identity))")
                exit(0)
            case .pairCode(let interface):
                var code = try PairingCode.readPairingDigits()
                try Spake2PlusProver.requireLibrary()
                let command = CodePairingCommand(code: code, interface: interface)
                PairingCode.zero(&code)
                command.run()
                withExtendedLifetime(command) { dispatchMain() }
            case .listPeers:
                let peers = PeerStore.shared.all()
                if peers.isEmpty {
                    print("No paired LOCachy receivers stored.")
                } else {
                    for peer in peers {
                        print("\(peer.hostID)\t\(peer.displayName)\t\(peer.identity)\tlastUsed=\(peer.lastUsedAt)")
                    }
                }
                exit(0)
            case .forgetPeer(let hostID):
                guard Wire.validHostID(hostID) else { throw SenderError("Invalid host identifier") }
                if try PeerStore.shared.remove(hostID: hostID) {
                    print("Removed stored credential for \(hostID)")
                    exit(0)
                } else {
                    fputs("locachy-macos: No stored credential for \(hostID)\n", stderr)
                    exit(1)
                }
            case .graphical:
                guard #available(macOS 14.0, *) else { throw SenderError("macOS 14 or later is required") }
                let app = NSApplication.shared
                let controller = ConnectionWindow()
                app.delegate = controller
                app.setActivationPolicy(.accessory)
                withExtendedLifetime(controller) { app.run() }
            case .connect(let endpoint, let hostID):
                guard #available(macOS 14.0, *) else { throw SenderError("macOS 14 or later is required") }
                try LinkInterfaces.require(endpoint)
                let sender: Sender
                if let hostID {
                    guard let peer = PeerStore.shared.lookup(hostID: hostID) else {
                        throw SenderError("No stored credential for \(hostID); import its pairing token or omit --host-id to enter the current cable code")
                    }
                    sender = try Sender(endpoint: endpoint, peer: peer)
                } else {
                    var key = try PairingCode.read()
                    defer { key.resetBytes(in: 0..<key.count) }
                    sender = try Sender(endpoint: endpoint, key: key)
                }
                sender.onHeld = { showing in
                    SenderLog.info(showing.isEmpty ? "Receiver is waiting to be chosen" : "Receiver is showing \(showing)")
                }
                sender.onRemembered = { result in
                    do {
                        let peer = try PeerStore.shared.save(result)
                        SenderLog.info("Remembered by \(result.name) (host=\(peer.hostID))")
                    } catch {
                        SenderLog.info("\(result.name) remembered this Mac, but the credential could not be stored: \(error)")
                    }
                }
                sender.onEnd = { _, code, _, _ in
                    InputCoordinator.shared.shutdown()
                    exit(code)
                }
                for number in [SIGINT, SIGTERM, SIGHUP] {
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                    source.setEventHandler { sender.stop() }
                    source.resume(); signals.append(source)
                }
                sender.run()
                withExtendedLifetime(sender) { dispatchMain() }
            }
        } catch {
            fputs("locachy-macos: \(error)\n", stderr)
            exit(2)
        }
    }
}
