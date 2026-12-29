// SPDX-License-Identifier: GPL-3.0-or-later
// One view of another computer's screen: a connection, its decoder, its sound and its window.
import AppKit
import CoreVideo

final class ViewSession {
    // Main thread, like everything here that is not marked otherwise.
    var onState: ((ViewState) -> Void)?
    // Once, with the reason in words. `byPerson` switches the view off: the person closed the window
    // while it showed the picture or "locked", or the owner called close().
    var onEnd: ((_ reason: String, _ authFailed: Bool, _ byPerson: Bool) -> Void)?
    // After onEnd: the person closed the window while it only waited, which
    // switches nothing off.
    var onDismissed: (() -> Void)?
    // After onEnd without `awaitsNext`: the person asks for a new connection.
    // Without it the button is not offered.
    var onConnectAgain: (() -> Void)?

    // After onEnd: the window waits for the next session and says why. False
    // when dialing again would change nothing (a refused credential, a stream
    // this Mac cannot show) or the view is switched off.
    private(set) var awaitsNext = false

    // The switch "Sound". It only silences this Mac: what the other computer sends stays the same.
    var playsSound = true { didSet { setSound() } }

    // The sessions with a window, by host ID. An ended one stays until its
    // window is closed or the next session of the same computer, started like
    // any other, takes the window over as it is: place, full screen and focus.
    private static var open: [String: ViewSession] = [:]
    static func frameKey(for hostID: String) -> String { "LOCachy view \(hostID)" }

    private let hostID: String
    private let name: String
    private let transport: SecureTransport
    private var window: ViewerWindow?
    private var conclusive = false      // The connection ends for a reason that dialing again does not change.
    // This session took a waiting window over, which goes on saying why until
    // the view works or ends for a reason of its own.
    private var continues = false
    private var unavailable: ViewUnavailable?
    private var pacer = RequestPacer()
    private var movements = Movements()
    private var gamepad: ViewerGamepad? // Main thread, only after welcome agrees.
    private var pointerLockNegotiated = false
    private var visible = false
    private var activity: (options: ProcessInfo.ActivityOptions, token: NSObjectProtocol)?
    private(set) var state = ViewState.connecting
    private var told: StreamSize? // The size in the last words.

    // The stream: acknowledgements, decoding and what may be shown. On its own
    // queue, so neither the connection nor the main thread waits for a picture.
    private let stream = DispatchQueue(label: "locachy.viewer.stream", qos: .userInteractive)
    private let decoder = ViewerDecoder()
    private var ledger = FrameLedger()
    private var stats = ViewStats()
    private var sendsSound = false      // The other computer agreed to it.
    private var limit: StreamLimit?     // What it encodes at most.
    private var surface: ViewerSurface? // Nil once the session has ended: the window may show the next one's.
    private var config: StreamConfig?
    private var dark = false            // The other computer is locked.
    private var announced = false       // The main thread knows that there is a picture to show.
    private var unseen = false          // The window waits for the first picture to appear with it.

    // Straight from the connection's queue: no picture is in its way here.
    private let sound = SoundPlayer()

    init(endpoint: ReceiverEndpoint, peer: StoredPeer, name: String) throws {
        hostID = peer.hostID
        self.name = name
        transport = try SecureTransport(endpoint: endpoint, peer: peer, role: .view)
        transport.onHeld = { [weak self] showing in DispatchQueue.main.async { self?.hold(showing) } }
        transport.onViewing = { [weak self] in DispatchQueue.main.async { self?.greet() } }
        transport.onControl2 = { [weak self] in self?.control($0) }
        transport.onVideo = { [weak self] payload in
            guard let self else { return }
            guard AccessUnit.isSound(payload) else {
                let now = CACurrentMediaTime()
                self.stream.async { self.video(payload, at: now) }
                return
            }
            if !self.sound.receive(payload) { self.conclude("\(name) sent an invalid sound message") }
        }
        sound.onFailure = { [weak self] reason in
            if let reason { SenderLog.info("The sound of \(name) cannot be played: \(reason)") }
            DispatchQueue.main.async { self?.window?.soundFailure = reason }
        }
        transport.onEnd = { [weak self] reason, authFailed, _ in
            DispatchQueue.main.async { self?.finish(reason, authFailed: authFailed) }
        }
    }

    // MARK: - For the owner

    // `byPerson`: a click caused it, and the window is there at once. Any other
    // opening stays unseen until there is a picture or "locked", so tries while
    // the other computer is busy open nothing. A window that is already there
    // is taken over as it is.
    func start(byPerson: Bool = false) {
        do {
            let window: ViewerWindow
            if let earlier = Self.open[hostID], let taken = earlier.handOver() {
                continues = earlier.awaitsNext
                window = taken
            } else {
                window = try ViewerWindow(name: name, frameKey: Self.frameKey(for: hostID))
            }
            if byPerson { window.appear(byPerson: true) }
            attach(window)
        } catch {
            conclusive = true
            finish(String(describing: error))
            return
        }
        window?.visibilityChanged()
        enter(.connecting)
        // What this Mac decodes is measured once and takes a moment; dial when it is known.
        DispatchQueue.global(qos: .userInitiated).async { [transport] in
            _ = ViewerCapabilities.videoCaps
            transport.start()
        }
    }

    // The person can see the window (or has it miniaturized), whatever it shows.
    var isOpen: Bool { window?.appeared == true }

    // For the menu: how far the view has come, and what size its picture has.
    func words(reason: String?) -> String {
        let text = state.words(reason: reason)
        guard state == .showing, let told else { return text }
        return "\(text) at \(told.words(window?.limit))"
    }

    // The owner's end that keeps the window for the next session: a move to a better link, say.
    func end(_ reason: String) {
        transport.sendObject(["type": "closing"])
        finish(reason)
    }

    // The window goes too.
    func close() {
        onDismissed = nil
        window?.dismiss()
        closed(switchesOff: true)
    }

    // MARK: - Window

    private func attach(_ window: ViewerWindow) {
        Self.open[hostID] = self
        self.window = window
        window.setRemotePointerLocked(false)
        window.soundFailure = nil // Of the session before.
        let surface = window.surface, unseen = !window.appeared
        stream.async { (self.surface, self.unseen) = (surface, unseen) }
        window.onGeometry = { [weak self] in self?.geometryChanged() }
        window.onVisible = { [weak self] in self?.visibilityChanged($0) }
        window.onFocus = { [weak self] in self?.gamepad?.setActive($0) }
        // Both only while the picture is shown.
        window.onMove = { [weak self] in
            guard let self else { return }
            self.movements.add($0, offer: self.transport.sendDroppable)
        }
        window.onInput = { [weak self] in
            guard let self else { return }
            self.movements.flush(self.transport.sendObject)
            let cancel = $0["type"] as? String == "cancel"
            if !cancel { self.gamepad?.flush() }
            self.transport.sendObject($0)
            if cancel { self.gamepad?.cancelledInput() }
        }
        window.onClosed = { [weak self] in
            guard let self else { return }
            self.closed(switchesOff: self.state == .showing || self.state == .locked)
        }
        window.onConnectAgain = { [weak self] in self?.onConnectAgain?() }
    }

    // Only an ended session gives its window away; the owner ends a live one first.
    private func handOver() -> ViewerWindow? {
        guard case .ended = state, let window else { return nil }
        detachGamepad()
        self.window = nil
        return window
    }

    // The window is gone. The person did it, or the owner through close().
    private func closed(switchesOff: Bool) {
        if Self.open[hostID] === self { Self.open[hostID] = nil }
        if case .ended = state {
            onDismissed?()
        } else {
            transport.sendObject(["type": "closing"])
            finish("Closed on this Mac", byPerson: switchesOff)
            // Not inside onEnd, so that the owner has dealt with that first.
            if !switchesOff { DispatchQueue.main.async { self.onDismissed?() } }
        }
        // AppKit is still closing it.
        DispatchQueue.main.async { [window] in withExtendedLifetime(window) {} }
        window = nil
    }

    private func enter(_ state: ViewState) {
        self.state = state
        switch state {
        case .connecting: if !continues { window?.setMessage("Connecting to \(name)…") }
        case .held: break // The window is unseen, or goes on saying what it says.
        case .waiting: if !continues { window?.setMessage("Waiting for the picture of \(name)…") }
        case .showing:
            continues = false
            window?.setMessage(nil)
            window?.appear(byPerson: false)
            // What was drawn under the words may never be reported as presented.
            // Without a new picture nothing would settle it, and no new one would come.
            window?.surface.drawAgain()
        case .locked:
            continues = false
            // The lock overlay deactivates input; a streamed lock screen is a picture like any other.
            window?.setMessage("\(name) is locked.\nUnlock it there to see and use its screen here.")
            window?.appear(byPerson: false)
        case .ended(let reason): showEnd(reason)
        }
        if state != .showing { movements = Movements() }
        setSound()
        keepAwake()
        onState?(state)
    }

    // A window that is covered or in the Dock goes on playing.
    private func setSound() { sound.play(playsSound && state == .showing && isOpen) }

    private func showEnd(_ reason: String) {
        if awaitsNext {
            window?.setMessage("Waiting for \(name)…", detail: reason)
        } else {
            window?.setMessage(reason, canConnectAgain: onConnectAgain != nil)
        }
    }

    // Someone may watch or play with the other computer's own controls: while
    // the picture can be seen, this Mac must not take that for idling. Without
    // it the app must still not nap: the other end hangs up without its pings.
    private func keepAwake() {
        let options: ProcessInfo.ActivityOptions?
        switch state {
        case .ended: options = nil
        case .showing where visible: options = [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical]
        default: options = .userInitiatedAllowingIdleSystemSleep
        }
        guard options != activity?.options else { return }
        if let activity { ProcessInfo.processInfo.endActivity(activity.token) }
        activity = options.map { ($0, ProcessInfo.processInfo.beginActivity(options: $0, reason: "Viewing \(name)")) }
    }

    private func geometryChanged() {
        guard let window else { return }
        if let next = pacer.want(window.request) {
            transport.sendObject(next.message)
        } else if pacer.satisfied(window.request) {
            // A window an odd pixel larger than any stream, say. Not inside AppKit's own resizing.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, let size = self.pacer.asked?.size,
                      self.pacer.satisfied(window.request) else { return }
                window.setStream(size, adapt: true)
                self.tell(size)
            }
        }
    }

    // Once the size rests: the menu is not made anew for every step of a drag.
    private func tell(_ size: StreamSize) {
        guard told != size, window?.inLiveResize == false else { return }
        told = size
        if state == .showing { onState?(state) }
    }

    // A hidden window pauses the other computer's encoder (FrameLedger).
    private func visibilityChanged(_ on: Bool) {
        visible = on
        keepAwake()
        stream.async {
            guard on else { self.ledger.pause(); return }
            if self.ledger.paused { self.stats.hidden() }
            self.acknowledge(self.ledger.resume())
        }
    }

    // MARK: - Connection

    // While another computer has the picture an open window goes, and an unseen
    // one takes its place: its size is what hello will ask for when it is this
    // Mac's turn.
    private func hold(_ showing: String) {
        switch state {
        case .connecting, .held: break
        default: return
        }
        let held = ViewState(heldFor: showing, thisMac: PeerStore.localName)
        if isOpen, held.isElsewhere {
            window?.dismiss()
            window = nil
            continues = false
            do {
                attach(try ViewerWindow(name: name, frameKey: Self.frameKey(for: hostID)))
            } catch {
                conclude(String(describing: error))
                return
            }
            window?.visibilityChanged()
        }
        enter(held)
    }

    private func greet() {
        switch state {
        case .connecting, .held: break
        default: return
        }
        guard let window else { return }
        let request = window.request
        pacer.hello(request)
        transport.sendObject(ViewerProfile.hello(request, videoCaps: ViewerCapabilities.videoCaps, host: PeerStore.localName))
        enter(.waiting)
    }

    // On the transport's queue: what the stream needs keeps its order with the video messages.
    private func control(_ object: [String: Any]) {
        do {
            switch object["type"] as? String {
            case "welcome":
                let profile = try ViewerProfile(welcome: object)
                stream.async { (self.sendsSound, self.limit) = (profile.sound, profile.limit) }
                DispatchQueue.main.async { self.agreed(profile) }
            case "streamConfig":
                let config = try StreamConfig(object)
                stream.async { self.configure(config) }
                DispatchQueue.main.async { self.answered(config) }
            case "screenState":
                let on = try Wire.boolean(object, "on")
                stream.async { self.setDark(!on) }
                DispatchQueue.main.async { self.screenTurned(on: on) }
            case "capsLockState":
                let on = try Wire.boolean(object, Wire.capsLockStateField)
                DispatchQueue.main.async { self.window?.setCapsLock(on) }
            case "pointerLock":
                guard let message = try PointerLock(object) else { break }
                DispatchQueue.main.async {
                    if self.pointerLockNegotiated { self.window?.setRemotePointerLocked(message.locked) }
                }
            case "gamepadRumble":
                DispatchQueue.main.async {
                    guard let gamepad = self.gamepad else { return } // Not negotiated or already ended.
                    do {
                        if let rumble = try GamepadRumble(object) { gamepad.apply(rumble) }
                    } catch { self.conclude("\(self.name) sent an invalid message: \(error)") }
                }
            case "unavailable":
                let reason = (object["reason"] as? String).flatMap(ViewUnavailable.init(rawValue:))
                DispatchQueue.main.async { self.unavailable = reason }
            default: break // Unknown messages are ignored, as on the other side.
            }
        } catch { conclude("\(name) sent an invalid message: \(error)") }
    }

    // On any queue. The main thread learns it before the transport's end reaches it.
    private func conclude(_ reason: String) {
        DispatchQueue.main.async { self.conclusive = true }
        transport.stop(reason)
    }

    private func agreed(_ profile: ViewerProfile) {
        if case .ended = state { return }
        pacer.negotiated = profile.displayConfig
        pacer.keep(within: profile.limit)
        window?.limit = profile.limit
        window?.capsLockNegotiated = profile.input.contains("capsLock")
        let motion = profile.input.contains("motion")
        pointerLockNegotiated = motion && profile.input.contains("pointerLock")
        if !pointerLockNegotiated { window?.setRemotePointerLocked(false) }
        window?.setMotionNegotiated(motion)
        if let window, profile.input.contains("gamepad") {
            guard gamepad == nil else { return }
            let gamepad = ViewerGamepad(send: transport.sendObject, offer: transport.sendDroppable,
                                        takesInput: { [weak window] in window?.takesInput == true })
            self.gamepad = gamepad
            gamepad.start()
        } else { detachGamepad() }
    }

    private func detachGamepad() {
        gamepad?.stop()
        gamepad = nil
    }

    private func answered(_ config: StreamConfig) {
        let next = pacer.answered(config.size)
        if let next { transport.sendObject(next.message) }
        window?.setStream(config.size, adapt: next == nil)
        if next == nil { tell(config.size) }
    }

    private func screenTurned(on: Bool) {
        switch state {
        case .waiting where !on, .showing where !on: enter(.locked)
        case .locked where on:
            enter(.waiting)
            // Nothing may change there for a while, so ask for the picture as it is.
            transport.sendObject(["type": "kf"])
        default: break
        }
    }

    private func finish(_ reason: String, authFailed: Bool = false, byPerson: Bool = false) {
        if case .ended = state { return }
        // The transport's reason, unless there is a better word for it.
        awaitsNext = !(conclusive || byPerson || authFailed)
        let text = ViewRefusal(endReason: reason)?.words(name) ?? (awaitsNext ? unavailable?.words(name) : nil) ?? reason
        detachGamepad()
        pointerLockNegotiated = false
        window?.endInput()
        transport.stop(reason)
        // Before the window can go to the next session: frames still being decoded find no surface.
        stream.sync {
            log(stats.finish())
            surface?.forget()
            surface = nil
            decoder.invalidate()
        }
        SenderLog.info("View of \(name): \(text)")
        enter(.ended(text))
        onEnd?(text, authFailed, byPerson)
        onEnd = nil
    }

    // MARK: - Stream (on `stream`)

    private func configure(_ config: StreamConfig) {
        self.config = config
        decoder.configure(codec: config.codec)
    }

    private func setDark(_ on: Bool) {
        dark = on
        announced = false
        if on { surface?.forget() }
    }

    // The numbers of a period: how fast and how late the pictures were, and why.
    private func log(_ numbers: ViewStats.Numbers?) {
        guard let numbers, let config else { return }
        let heard = sendsSound ? "\(sound.takeUnderruns()) sound underruns" : "without sound"
        SenderLog.info("View of \(name): \(numbers.words), \(config.codec.rawValue) \(config.size.words(limit)) decoded in "
                       + "\(decoder.software ? "software" : "hardware"), \(transport.medium), \(heard)")
    }

    private func video(_ payload: Data, at now: TimeInterval) {
        guard surface != nil else { return }
        let id = ledger.receive()
        log(stats.receive(id, at: now))
        guard let config else {
            conclude("\(name) sent a picture before the size of the stream")
            return
        }
        let begun = CACurrentMediaTime()
        let submitted = decoder.decode(payload, id: id) { [weak self] buffer, status in
            let took = CACurrentMediaTime() - begun
            self?.stream.async {
                if buffer != nil { self?.stats.decoded(in: took) }
                self?.decoded(id, buffer, status, config.size)
            }
        }
        guard case .dropped(let loss) = submitted else { return }
        dropped(id)
        recover(loss)
    }

    private func decoded(_ id: Int, _ buffer: CVPixelBuffer?, _ status: OSStatus, _ size: StreamSize) {
        guard let surface else { return }
        let loss = decoder.finished(id, decoded: buffer != nil, status)
        if let buffer, loss == nil, !dark {
            surface.show(ViewerSurface.Picture(buffer: buffer, size: size) { [weak self] step in
                self?.stream.async { self?.reached(step, id) }
            })
            // Nothing is drawn for a window that is not there yet.
            if unseen { unseen = false; announce() }
        } else {
            dropped(id)
        }
        if let loss { recover(loss) }
    }

    private func recover(_ loss: ViewerDecoder.Loss) {
        switch loss {
        case .none: break
        case .keyframe(let reason):
            SenderLog.info("View of \(name): \(reason); asking for a keyframe")
            transport.sendObject(["type": "kf"])
        case .unusable(let reason): conclude("The picture of \(name) cannot be shown: \(reason)")
        }
    }

    private func reached(_ step: ViewerSurface.Step, _ id: Int) {
        switch step {
        case .committed: announce()
        case .presented(let time):
            stats.show(id, at: time)
            acknowledge(ledger.present(id))
        case .dropped: dropped(id)
        }
    }

    // The words over the picture go as soon as there is one. Waiting for it to
    // be presented could be for ever: they cover it.
    private func announce() {
        guard !announced, !dark, surface != nil else { return }
        announced = true
        let software = decoder.software
        DispatchQueue.main.async {
            self.window?.softwareDecoding = software
            if self.state == .waiting { self.enter(.showing) }
        }
    }

    private func dropped(_ id: Int) {
        stats.drop(id)
        acknowledge(ledger.drop(id))
    }

    private func acknowledge(_ count: Int) {
        for _ in 0..<count { transport.sendObject(["type": "frameShown"]) }
    }
}
