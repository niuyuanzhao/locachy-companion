// SPDX-License-Identifier: GPL-3.0-or-later
// This Mac's keyboard and pointer as the messages extdisplay-sender.c takes.
import AppKit
import Carbon

// The active keyboard layout as text per key: what a key types with only Shift
// and Option looked at. Control, Command and Caps Lock are the receiver's business.
struct KeyText {
    private let type: (_ code: CGKeyCode, _ shift: Bool, _ option: Bool) -> String?
    // A layout that cannot type all of ASCII without Option (German, French,
    // Spanish) has it where a PC has AltGr, so the right Option key is AltGr.
    let rightOptionIsAltGr: Bool

    init(_ type: @escaping (_ code: CGKeyCode, _ shift: Bool, _ option: Bool) -> String?) {
        self.type = type
        let plain = Set((0...127).flatMap { code in [false, true].compactMap { type(CGKeyCode(code), $0, false) } })
        rightOptionIsAltGr = !(0x20...0x7e).allSatisfy { plain.contains(String(UnicodeScalar(UInt8($0)))) }
    }

    // Main thread only (Text Input Sources).
    static func current() -> KeyText {
        let snapshot = KeyMapping.snapshotKeyboardLayouts()
        let layout = snapshot.layouts.first
        return KeyText { code, shift, option in
            guard let layout else { return nil }
            return layout.withUnsafeBytes { raw -> String? in
                guard let base = raw.baseAddress else { return nil }
                let modifiers = (shift ? UInt32(shiftKey >> 8) : 0) | (option ? UInt32(optionKey >> 8) : 0)
                var state: UInt32 = 0, length = 0
                var characters = [UniChar](repeating: 0, count: 8)
                let status = UCKeyTranslate(base.assumingMemoryBound(to: UCKeyboardLayout.self), code,
                                            UInt16(kUCKeyActionDown), modifiers, snapshot.keyboardType,
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &state,
                                            characters.count, &length, &characters)
                return status == noErr && length > 0 ? String(utf16CodeUnits: characters, count: length) : nil
            }
        }
    }

    // The XKB keysym of the character, or 0 for a key that types none: 0 means
    // "this position", which is right for Return, arrows and modifiers in any layout.
    func keysym(_ code: CGKeyCode, shift: Bool, option: Bool, capsLock: Bool) -> UInt32 {
        guard var text = type(code, shift, option) else { return 0 }
        if capsLock { text = text == text.lowercased() ? text.uppercased() : text.lowercased() }
        guard text.unicodeScalars.count == 1, let value = text.unicodeScalars.first?.value else { return 0 }
        switch value {
        case 0x20...0x7e, 0xa0...0xff: return value
        case 0x100..<0xe000, 0xf900...0x10ffff: return 0x0100_0000 | value
        default: return 0 // Control characters and the private use area (arrows, function keys).
        }
    }
}

// Keys as {"type":"key"} messages. KeyMap is read in reverse: the positions a
// receiver's keys have on a Mac are the positions a Mac's keys have there.
struct WireKeys {
    private static let device = 1
    private static let capsLockCode = 58, functionKey: CGKeyCode = 63
    // Mac keys several Linux keys map to: the one an Apple keyboard reports
    // itself (Kana, Eisu). For every other key the lowest code is the plain one.
    private static let preferred: [CGKeyCode: Int] = [104: 122, 102: 123]
    private static let evdev: [CGKeyCode: Int] = {
        var result: [CGKeyCode: Int] = [:]
        for code in 1...767 {
            if let mac = KeyMap.macKeyCode(forEvdev: code), result[mac] == nil { result[mac] = code }
        }
        // Fn acts inside the keyboard and never reaches Linux from a real one.
        result[functionKey] = nil
        return result.merging(preferred) { $1 }
    }()
    // The device bit of each modifier key in an event's flags (IOLLEvent.h NX_DEVICE*).
    private static let deviceBits: [CGKeyCode: UInt64] = [
        59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000
    ]

    // The other end owns Caps Lock and is told to toggle (capsLockToggle).
    var capsLockNegotiated = false
    private var held: [Int: UInt32] = [:] // evdev code: the keysym of its press
    var isEmpty: Bool { held.isEmpty }

    // An ISO keyboard has the keys left of 1 and right of the left Shift
    // swapped in its key codes compared with an ANSI one (kVK_ISO_Section).
    static func code(_ mac: CGKeyCode, iso: Bool) -> Int? {
        switch mac {
        case 10 where iso: return evdev[50]
        case 50 where iso: return evdev[10]
        default: return evdev[mac]
        }
    }

    static func modifiers(_ flags: CGEventFlags, altGr: Bool) -> Int {
        var bits = 0
        if flags.contains(.maskShift) { bits |= 1 }
        if flags.contains(.maskControl) { bits |= 2 }
        if flags.contains(.maskCommand) { bits |= 8 }
        if flags.contains(.maskAlternate) {
            let left = flags.rawValue & deviceBits[58]! != 0, right = flags.rawValue & deviceBits[61]! != 0
            if left || !(altGr && right) { bits |= 4 }
            if altGr && right { bits |= 16 }
        }
        return bits
    }

    // A press or release; the other end repeats held keys itself.
    mutating func key(_ mac: CGKeyCode, down: Bool, flags: CGEventFlags, iso: Bool, text: KeyText) -> [[String: Any]] {
        guard let code = Self.code(mac, iso: iso), down != (held[code] != nil) else { return [] }
        let modifiers = Self.modifiers(flags, altGr: text.rightOptionIsAltGr)
        let keysym = held[code] ?? text.keysym(mac, shift: modifiers & 1 != 0, option: modifiers & 16 != 0,
                                              capsLock: !capsLockNegotiated && flags.contains(.maskAlphaShift))
        held[code] = down ? keysym : nil
        return [message(code, keysym, down: down, flags: flags, text: text)]
    }

    // A flagsChanged event. The modifiers are those after it: the other end
    // sets them before it injects the key, and a click that follows needs them.
    mutating func modifier(_ mac: CGKeyCode, flags: CGEventFlags, text: KeyText) -> [[String: Any]] {
        guard let bit = Self.deviceBits[mac], let code = Self.evdev[mac] else { return [] }
        let down = flags.rawValue & bit != 0
        guard down != (held[code] != nil) else { return [] }
        held[code] = down ? 0 : nil
        return [message(code, 0, down: down, flags: flags, text: text)]
    }

    // One flagsChanged is one press of Caps Lock; macOS reports no release.
    func capsLock(flags: CGEventFlags, text: KeyText) -> [[String: Any]] {
        capsLockNegotiated ? [["type": "capsLockToggle"]]
            : [true, false].map { message(Self.capsLockCode, 0, down: $0, flags: flags, text: text) }
    }

    mutating func releaseAll() { held.removeAll() }

    private func message(_ code: Int, _ keysym: UInt32, down: Bool, flags: CGEventFlags, text: KeyText) -> [String: Any] {
        let capsLock = !capsLockNegotiated && flags.contains(.maskAlphaShift)
        return ["type": "key", "device": Self.device, "code": code, "keysym": Int(keysym),
                "modifiers": Self.modifiers(flags, altGr: text.rightOptionIsAltGr) | (capsLock ? 32 : 0),
                "locks": capsLock ? 1 : 0, "state": down ? 1 : 0, "mapping": "logical"]
    }
}

// The pointer while the connection is behind: a movement it does not take
// waits, but never as a queue of old ones. Of positions only the newest counts;
// relative movements add up, so none is lost.
struct Movements {
    enum Movement: Equatable {
        case pointer(CGPoint) // 0..1 of the picture
        case motion(CGPoint)  // stream pixels

        var message: [String: Any] {
            switch self {
            case .pointer(let at): return ["type": "pointer", "x": Double(at.x), "y": Double(at.y)]
            case .motion(let by): return ["type": "motion", "dx": Double(by.x), "dy": Double(by.y)]
            }
        }
    }
    static let motionLimit = 100_000.0 // The most one message may carry (extdisplay-sender.c).

    // In the order they have to arrive; more than one only after a change
    // between the two kinds, or beyond the limit.
    private(set) var waiting: [Movement] = []

    // `offer` answers false for what the connection does not take now.
    mutating func add(_ movement: Movement, offer: ([String: Any]) -> Bool) {
        switch (waiting.last, movement) {
        case (.pointer?, .pointer): waiting[waiting.count - 1] = movement
        case (.motion(let sum)?, .motion(let by)) where max(abs(sum.x + by.x), abs(sum.y + by.y)) <= Self.motionLimit:
            waiting[waiting.count - 1] = .motion(CGPoint(x: sum.x + by.x, y: sum.y + by.y))
        default: waiting.append(movement)
        }
        while let first = waiting.first, offer(first.message) { waiting.removeFirst() }
    }

    // Before anything that happens where the pointer is: a button, a key, a scroll.
    mutating func flush(_ send: ([String: Any]) -> Void) {
        for movement in waiting { send(movement.message) }
        waiting = []
    }
}

enum WirePointer {
    // The first eight buttons of a mouse are BTN_LEFT..BTN_TASK in the same order.
    static func button(_ number: Int) -> Int? { (0...7).contains(number) ? 272 + number : nil }

    enum Phase: Int { case none, begin, update, end, cancel }
    enum Source: Int { case wheel = 1, finger = 2, continuous = 3 }
    static let wheelStep = 15.0 // One wheel step in pixels (base.h, scroll_dx).

    // Deltas have the sign of the wire and of macOS: positive moves the content
    // down or right. Begin, end and cancel carry none. Momentum is not sent:
    // Linux programs scroll on by themselves after the fingers lift.
    static func scroll(dx: Double, dy: Double, precise: Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase) -> [[String: Any]] {
        func message(_ dx: Double, _ dy: Double, _ phase: Phase, _ source: Source) -> [String: Any] {
            ["type": "scroll", "dx": dx, "dy": dy, "phase": phase.rawValue, "source": source.rawValue]
        }
        guard momentum.isEmpty else { return [] }
        let moved = dx != 0 || dy != 0
        // macOS accelerates a notched wheel to fractions of a line (0.1 for a
        // slow notch). Programs count whole steps, so every notch is at least one.
        func steps(_ lines: Double) -> Double { lines.rounded(.awayFromZero) * wheelStep }
        guard precise else { return moved ? [message(steps(dx), steps(dy), .update, .wheel)] : [] }
        guard !phase.isEmpty else { return moved ? [message(dx, dy, .none, .continuous)] : [] }
        var result: [[String: Any]] = []
        if phase.contains(.began) { result.append(message(0, 0, .begin, .finger)) }
        if moved { result.append(message(dx, dy, .update, .finger)) }
        if phase.contains(.ended) { result.append(message(0, 0, .end, .finger)) }
        if phase.contains(.cancelled) { result.append(message(0, 0, .cancel, .finger)) }
        return result
    }

    // `pixel` from the top left of the picture, which covers `size` of the
    // screen's. Nil outside it, unless a held button drags on.
    static func normalized(_ pixel: CGPoint, in size: CGSize, clamped: Bool) -> CGPoint? {
        let x = pixel.x / size.width, y = pixel.y / size.height
        guard clamped || ((0..<1).contains(x) && (0..<1).contains(y)) else { return nil }
        return CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
    }

    // Movement without the pointer acceleration of macOS. Events another
    // program made carry only the accelerated one.
    static func motion(_ event: NSEvent) -> CGPoint {
        guard let raw = event.cgEvent else { return CGPoint(x: event.deltaX, y: event.deltaY) }
        let x = raw.getDoubleValueField(.eventUnacceleratedPointerMovementX)
        let y = raw.getDoubleValueField(.eventUnacceleratedPointerMovementY)
        return x != 0 || y != 0 ? CGPoint(x: x, y: y) : CGPoint(x: event.deltaX, y: event.deltaY)
    }
}
