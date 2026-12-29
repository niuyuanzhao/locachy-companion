// SPDX-License-Identifier: GPL-3.0-or-later
import CoreHaptics
import Foundation
import GameController

// One client per negotiated view. Only a window that can take input sends
// snapshots or plays rumble; the remote controller stays plugged in on blur.
final class ViewerGamepad {
    private let send: ([String: Any]) -> Void
    private let offer: ([String: Any]) -> Bool
    private let takesInput: () -> Bool
    private var queue = GamepadQueue()
    private var poll: Timer?
    private var motors: [Int: [GamepadMotor]] = [:]
    private var focused = false
    fileprivate var active: Bool { focused && takesInput() }

    init(send: @escaping ([String: Any]) -> Void, offer: @escaping ([String: Any]) -> Bool,
         takesInput: @escaping () -> Bool) {
        self.send = send
        self.offer = offer
        self.takesInput = takesInput
    }

    func start() {
        GamepadMonitor.shared.add(self)
        setActive(takesInput())
    }

    func stop() {
        setActive(false)
        GamepadMonitor.shared.remove(self)
    }

    func setActive(_ on: Bool) {
        guard focused != on else { return }
        focused = on
        let monitor = GamepadMonitor.shared
        monitor.focusChanged()
        if on {
            snapshot()
        } else {
            for id in monitor.controllers.keys {
                queue.neutralize(id, send: send)
                motors[id]?.forEach { $0.stop() }
            }
            watchQueue()
        }
    }

    fileprivate func connect(_ id: Int, controller: GCController) {
        let haptics = controller.haptics
        if let haptics {
            let supported = haptics.supportedLocalities
            let separate = supported.contains(.leftHandle) && supported.contains(.rightHandle)
            let localities: [GCHapticsLocality] = separate ? [.leftHandle, .rightHandle] : [.default]
            motors[id] = localities.map { GamepadMotor(id: id, haptics: haptics, locality: $0) }
        }
        send(GamepadState.connectMessage(id: id, connected: true, rumble: haptics != nil))
        if let pad = controller.extendedGamepad { changed(id, pad) }
    }

    fileprivate func disconnect(_ id: Int) {
        motors.removeValue(forKey: id)?.forEach { $0.stop() }
        queue.remove(id)
        watchQueue()
        send(GamepadState.connectMessage(id: id, connected: false, rumble: false))
    }

    fileprivate func changed(_ id: Int, _ pad: GCExtendedGamepad) {
        guard active else { return }
        queue.add(GamepadState(pad), id: id, offer: offer, send: send)
        watchQueue()
    }

    func flush() {
        guard active else { return }
        queue.flush(send)
        watchQueue()
    }

    // A keyboard/pointer cancel also resets gamepads on the host. If the view
    // still takes input (e.g. a local shortcut), restore its held controls.
    func cancelledInput() {
        guard active else { return }
        queue = GamepadQueue()
        snapshot()
        watchQueue()
    }

    private func snapshot() {
        guard active else { return }
        for (id, controller) in GamepadMonitor.shared.controllers {
            if let pad = controller.extendedGamepad { changed(id, pad) }
        }
    }

    // The transport only offers a non-blocking send, not a control-drained
    // callback. Poll only while there is a snapshot left to send, even if the
    // sticks have come to rest and no more controller callbacks will arrive.
    private func watchQueue() {
        if active && queue.hasPending {
            guard poll == nil else { return }
            let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                if self.active { self.queue.drain(self.offer) }
                self.watchQueue()
            }
            poll = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            poll?.invalidate()
            poll = nil
        }
    }

    func apply(_ rumble: GamepadRumble) {
        guard let motors = motors[rumble.id] else { return }
        guard active, rumble.strong != 0 || rumble.weak != 0 else {
            motors.forEach { $0.stop() }
            return
        }
        let strong = Float(rumble.strong), weak = Float(rumble.weak)
        let duration = rumble.durationMs == 0 ? TimeInterval(GCHapticDurationInfinite) : TimeInterval(rumble.durationMs) / 1000
        for motor in motors {
            switch motor.locality {
            case .leftHandle: motor.play(level: strong, sharpness: 0.2, duration: duration)
            case .rightHandle: motor.play(level: weak, sharpness: 0.8, duration: duration)
            default:
                let sharpness = (0.2 * strong + 0.8 * weak) / (strong + weak)
                motor.play(level: max(strong, weak), sharpness: sharpness, duration: duration)
            }
        }
    }
}

// GameController has one change handler per physical controller, even when
// several views are connected. All clients and callbacks here use the main queue.
private final class GamepadMonitor {
    static let shared = GamepadMonitor()
    private let clients = NSHashTable<ViewerGamepad>.weakObjects()
    private var observers: [NSObjectProtocol] = []
    private(set) var controllers: [Int: GCController] = [:]

    func add(_ client: ViewerGamepad) {
        clients.add(client)
        if !observers.isEmpty {
            for (id, controller) in controllers { client.connect(id, controller: controller) }
            return
        }
        for event in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                guard let controller = note.object as? GCController else { return }
                if event == .GCControllerDidConnect { self?.connect(controller) } else { self?.disconnect(controller) }
            })
        }
        GCController.controllers().forEach(connect)
    }

    func remove(_ client: ViewerGamepad) {
        clients.remove(client)
        for id in controllers.keys { client.disconnect(id) }
        guard clients.allObjects.isEmpty else { return }
        for controller in controllers.values { controller.extendedGamepad?.valueChangedHandler = nil }
        controllers.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    func focusChanged() {
        // A menu-bar app must opt in; forwarding still requires the view to be
        // key in the active app, with no sheet or overlay covering the stream.
        GCController.shouldMonitorBackgroundEvents = clients.allObjects.contains { $0.active }
    }

    private func connect(_ controller: GCController) {
        guard let pad = controller.extendedGamepad, !controllers.values.contains(where: { $0 === controller }),
              let id = (0..<GamepadState.maxControllers).first(where: { controllers[$0] == nil }) else { return }
        controllers[id] = controller
        controller.handlerQueue = .main
        pad.valueChangedHandler = { [weak self, weak controller] pad, _ in
            guard let self, let controller, self.controllers[id] === controller else { return }
            for client in self.clients.allObjects { client.changed(id, pad) }
        }
        for client in clients.allObjects { client.connect(id, controller: controller) }
    }

    private func disconnect(_ controller: GCController) {
        guard let id = controllers.first(where: { $0.value === controller })?.key else { return }
        controller.extendedGamepad?.valueChangedHandler = nil
        controllers[id] = nil
        for client in clients.allObjects { client.disconnect(id) }
        // If a fifth controller was already plugged in, fill the freed slot.
        for candidate in GCController.controllers() where candidate !== controller { connect(candidate) }
    }
}

private extension GamepadState {
    init(_ pad: GCExtendedGamepad) {
        let buttons: [(Button, GCControllerButtonInput?)] = [
            (.south, pad.buttonA), (.east, pad.buttonB), (.west, pad.buttonX), (.north, pad.buttonY),
            (.leftShoulder, pad.leftShoulder), (.rightShoulder, pad.rightShoulder),
            (.select, pad.buttonOptions), (.start, pad.buttonMenu), (.home, pad.buttonHome),
            (.leftThumb, pad.leftThumbstickButton), (.rightThumb, pad.rightThumbstickButton)
        ]
        let left = pad.leftThumbstick, right = pad.rightThumbstick
        self = Self.snapshot(buttons: buttons.reduce(0) { $0 | ($1.1?.isPressed == true ? $1.0.mask : 0) },
                             left: (left.xAxis.value, left.yAxis.value), right: (right.xAxis.value, right.yAxis.value),
                             triggers: (pad.leftTrigger.value, pad.rightTrigger.value),
                             hx: Self.hat(negative: pad.dpad.left.isPressed, positive: pad.dpad.right.isPressed),
                             hy: Self.hat(negative: pad.dpad.up.isPressed, positive: pad.dpad.down.isPressed))
    }
}

private final class GamepadMotor {
    let locality: GCHapticsLocality
    private let id: Int
    private let haptics: GCDeviceHaptics
    private var engine: CHHapticEngine?
    private var starting = false
    private var player: CHHapticAdvancedPatternPlayer?
    private var pending: CHHapticEvent?
    private var reported = Set<String>()

    init(id: Int, haptics: GCDeviceHaptics, locality: GCHapticsLocality) {
        self.id = id
        self.haptics = haptics
        self.locality = locality
    }

    func play(level: Float, sharpness: Float, duration: TimeInterval) {
        pending = nil
        if let player {
            self.player = nil
            do { try player.stop(atTime: CHHapticTimeImmediate) }
            catch { report("cannot stop playback: \(error)"); stop() }
        }
        guard level > 0 else { return }
        pending = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: level / Float(UInt16.max)),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
        ], relativeTime: 0, duration: duration)
        guard !starting else { return }
        if let engine { playPending(on: engine) } else { start() }
    }

    private func start() {
        guard let engine = haptics.createEngine(withLocality: locality) else {
            pending = nil
            report("macOS could not create a haptic engine")
            return
        }
        self.engine = engine
        starting = true
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = true
        engine.stoppedHandler = { [weak self, weak engine] reason in
            DispatchQueue.main.async {
                guard let self, let engine, self.engine === engine else { return }
                if reason != .idleTimeout && reason != .gameControllerDisconnect {
                    self.report("haptic engine stopped (reason \(reason.rawValue))")
                }
                self.clearEngine()
            }
        }
        engine.resetHandler = { [weak self, weak engine] in
            DispatchQueue.main.async {
                guard let self, let engine, self.engine === engine else { return }
                self.report("macOS reset the haptic engine")
                self.stop()
            }
        }
        engine.start { [weak self, weak engine] error in
            DispatchQueue.main.async {
                guard let self, let engine, self.engine === engine else { return }
                self.starting = false
                if let error {
                    self.report("cannot start the haptic engine: \(error)")
                    self.stop()
                } else {
                    self.playPending(on: engine)
                }
            }
        }
    }

    private func playPending(on engine: CHHapticEngine) {
        guard let event = pending else { return }
        pending = nil
        do {
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            let player = try engine.makeAdvancedPlayer(with: pattern)
            self.player = player
            player.completionHandler = { [weak self, weak player] error in
                DispatchQueue.main.async {
                    guard let self, let player, self.player === player else { return }
                    self.player = nil
                    if let error { self.report("playback failed: \(error)"); self.stop() }
                }
            }
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            report("cannot play rumble: \(error)")
            stop()
        }
    }

    func stop() {
        let engine = self.engine
        clearEngine()
        // Stopping the engine also stops any indefinite effect or pending playback.
        engine?.stop { [self] error in
            if let error { DispatchQueue.main.async { self.report("cannot stop the haptic engine: \(error)") } }
        }
    }

    private func clearEngine() { (engine, player, pending, starting) = (nil, nil, nil, false) }

    private func report(_ reason: String) {
        guard reported.insert(reason).inserted else { return }
        SenderLog.info("View gamepad \(id + 1) (\(locality.rawValue)): \(reason). Controller input is unaffected; reconnect the controller if rumble does not return.")
    }
}
