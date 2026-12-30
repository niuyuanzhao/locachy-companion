// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreFoundation
import CoreMedia

struct SenderError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// OpenDisplay pv3 framing over authenticated LOCachy TLS.
// Discovery is separate and unauthenticated. No mirror fallback, clipboard,
// file transfer, or power commands exist in the authenticated stream; the
// sender only reports its own screen (screenState) for the receiver to follow.
enum Wire {
    static let maxFrame = 8 * 1024 * 1024
    static let maxControl = 32767
    // Receiver-paced video, like RFB pull pacing (RFC 6143 §7.5.3): a receiver
    // whose hello carries "frameAck":true answers every video message with one
    // {"type":"frameShown"}, in order, once it has presented or dropped it. At
    // most this many video messages are unacknowledged: one on the wire or
    // decoding, one queued. EXTDISPLAY_FRAME_WINDOW in extdisplay-protocol.h
    // is the same contract. In a view the other computer sends: it measures
    // how many it needs, up to 16, and nothing here counts on a number.
    static let frameWindow = 2
    // EXTDISPLAY_DIM_*, EXTDISPLAY_PIXELS_MAX and EXTDISPLAY_FPS_MAX in extdisplay-protocol.h.
    static let sides = 64...8192
    static let maxPixels = 8192 * 4608
    static let frameRates = 1...240
    static let scales = 0.5...4.0
    // The session-code identity; paired credentials derive a fresh identity per dial.
    static let identity = "locachy-session"
    // TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 (RFC 7905): PSK with an ephemeral key exchange.
    static let pskSuite: UInt16 = 0xCCAC
    static let alpn = "locachy-extdisplay-v2"
    static let capabilities = ["key", "button", "cancel", "pointer", "scroll"]
    static let optionalCapabilities = ["touch", "tablet", "capsLock", "screenState", "gesture"]
    // Mac-authoritative Caps Lock state: {"type":"capsLockState","caps":Bool} (two keys only).
    static let capsLockStateField = "caps"

    static func decodeHex(_ text: String, allowUppercase: Bool = false) -> Data? {
        func nibble(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: return byte - 0x30
            case 0x61...0x66: return byte - 0x61 + 10
            case 0x41...0x46 where allowUppercase: return byte - 0x41 + 10
            default: return nil
            }
        }
        let chars = Array(text.utf8)
        guard chars.count.isMultiple(of: 2) else { return nil }
        var out = Data(capacity: chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else {
                out.resetBytes(in: 0..<out.count)
                return nil
            }
            out.append((hi << 4) | lo)
        }
        return out
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // Host IDs as locachy-pair writes them: 8-64 of [A-Za-z0-9_-].
    static func validHostID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 8 && bytes.count <= 64 else { return false }
        return bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39)      // 0-9
                || (b >= 0x41 && b <= 0x5a) // A-Z
                || (b >= 0x61 && b <= 0x7a) // a-z
                || b == 0x5f || b == 0x2d   // '_', '-'
        }
    }

    // A name exactly as the wire carries it: at most 64 printable ASCII bytes.
    static func wireName(_ value: Any?, allowEmpty: Bool) -> String? {
        guard let text = value as? String, allowEmpty || !text.isEmpty, text.utf8.count <= 64,
              text.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
        return text
    }

    // Maps any text to a wire name: printable ASCII only, runs of spaces
    // collapsed, trimmed, at most 64 bytes; `fallback` when nothing is left.
    static func printableName(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        var out = ""
        var prevSpace = false
        for scalar in raw.unicodeScalars {
            guard scalar.value >= 0x20, scalar.value <= 0x7e else { continue }
            if scalar == " " {
                if !out.isEmpty && !prevSpace { out.append(" "); prevSpace = true }
            } else {
                out.append(Character(scalar))
                prevSpace = false
            }
            if out.count >= 64 { break }
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? fallback : trimmed
    }

    // This Mac's name for receivers: the computer name transliterated by ICU
    // (Any-Latin; Latin-ASCII), then as printable ASCII, else "Mac".
    static func localName(_ computerName: String?) -> String {
        let latin = computerName?.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false)
        return printableName(latin ?? computerName, fallback: "Mac")
    }

    // Compact JSON with string values in the given key order, for messages the
    // receiver documents byte for byte (lobby commands, pairing frames).
    static func compactJSON(_ fields: KeyValuePairs<String, String>) -> Data {
        func quoted(_ text: String) -> String {
            var out = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\""
        }
        return Data(("{" + fields.map { quoted($0.key) + ":" + quoted($0.value) }.joined(separator: ",") + "}").utf8)
    }

    static func frame(_ payload: Data) throws -> Data {
        guard !payload.isEmpty, payload.count <= maxFrame else { throw SenderError("Invalid frame size") }
        var size = UInt32(payload.count).bigEndian
        var result = Data(bytes: &size, count: 4)
        result.append(payload)
        return result
    }
    static func json(_ object: [String: Any]) throws -> Data {
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard bytes.count <= maxControl else { throw SenderError("Control message too large") }
        return bytes
    }
    // OpenDisplay's demux: a payload that is not a control message is video.
    static func isControl(_ payload: Data) -> Bool {
        payload.first == 123 && payload.count <= maxControl && !payload.contains(0)
    }
    // `typed` objects are messages and carry a string "type"; sealed pairing boxes do not.
    static func object(_ data: Data, typed: Bool = true) throws -> [String: Any] {
        guard isControl(data), let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              !typed || object["type"] is String else { throw SenderError("Invalid control message") }
        return object
    }
    static func integer(_ object: [String: Any], _ name: String, _ range: ClosedRange<Int>) throws -> Int {
        guard let value = object[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, value.doubleValue.rounded() == value.doubleValue,
              value.doubleValue >= Double(range.lowerBound), value.doubleValue <= Double(range.upperBound)
        else { throw SenderError("Invalid \(name)") }
        return value.intValue
    }
    static func number(_ object: [String: Any], _ name: String, _ range: ClosedRange<Double>) throws -> Double {
        guard let value = object[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, range.contains(value.doubleValue)
        else { throw SenderError("Invalid \(name)") }
        return value.doubleValue
    }
    static func boolean(_ object: [String: Any], _ name: String) throws -> Bool {
        guard let value = object[name] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID()
        else { throw SenderError("Invalid \(name)") }
        return value.boolValue
    }
}

struct Panel: Equatable {
    // H.264 High level 5.2: 2,073,600 macroblocks per second (MaxMBPS).
    static let maxMacroblocksPerSecond = 2_073_600
    // The refresh rate of every mode the virtual display is created with
    // (patches/session-display.patch); it draws no more pictures than that.
    static let virtualDisplayRate = 60

    static func h264SafeRate(width: Int, height: Int, requested: Int) -> Int {
        let macroblocks = max(1, ((width + 15) / 16) * ((height + 15) / 16))
        let levelRate = maxMacroblocksPerSecond / macroblocks
        guard levelRate < requested else { return requested }
        // One frame of headroom below the nominal limit, as the level allows.
        return max(1, levelRate - 1)
    }

    let width: Int
    let height: Int
    let scale: Int
    let fps: Int
    let codec: String
    let supportedInput: Set<String>
    let deviceName: String
    let hostName: String
    let machineModel: String
    let hostID: String?
    let peerGrantIdentity: String?
    let peerGrantCode: String?
    // The receiver acknowledges every video message (Wire.frameWindow).
    let frameAck: Bool

    var streamCodec: String {
        codec.hasPrefix("hevc") ? "hevc" : "h264"
    }

    // Keys DisplayModeDB. Deliberately independent of hostID so saved scaling
    // choices from earlier releases keep matching after an upgrade.
    var identityKey: String {
        if !hostName.isEmpty || !machineModel.isEmpty {
            return "host=\(hostName)|model=\(machineModel)|panel=\(width)x\(height)"
        }
        return "device=\(deviceName)|panel=\(width)x\(height)"
    }

    var displayLabel: String {
        let host = hostName.lowercased() == "locachy" ? "" : hostName
        let device = deviceName.lowercased() == "locachy" ? "" : deviceName
        let suffix: String
        if !host.isEmpty {
            suffix = host
        } else if !device.isEmpty {
            suffix = device
        } else if !machineModel.isEmpty {
            suffix = machineModel
        } else if let hostID, !hostID.isEmpty {
            suffix = String(hostID.prefix(8))
        } else {
            suffix = ""
        }
        return suffix.isEmpty ? "LOCachy" : "LOCachy-\(suffix)"
    }

    private static func sanitizeHostID(_ raw: String?) -> String? {
        guard let raw, Wire.validHostID(raw) else { return nil }
        return raw
    }

    private static func sanitizePeerIdentity(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let bytes = Array(raw.utf8)
        guard bytes.count <= 128 else { return nil }
        let ok = bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5a)
                || (b >= 0x61 && b <= 0x7a)
                || b == 0x5f || b == 0x2d || b == 0x2e
        }
        return ok ? raw : nil
    }

    private static func sanitizeLabel(_ raw: String?) -> String {
        guard let raw else { return "" }
        var out = ""
        var prevSpace = false
        for scalar in raw.unicodeScalars {
            guard scalar.value >= 0x20, scalar.value <= 0x7e, scalar != "|", scalar != "\"", scalar != "\\" else { continue }
            if scalar == " " {
                if !out.isEmpty && !prevSpace { out.append(" "); prevSpace = true }
            } else {
                out.append(Character(scalar))
                prevSpace = false
            }
            if out.count >= 64 { break }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    init(hello: [String: Any], discoveredHostID: String? = nil) throws {
        guard hello["type"] as? String == "hello", try Wire.integer(hello, "locachy", 1...1) == 1,
              try Wire.integer(hello, "pv", 3...3) == 3,
              try Wire.boolean(hello, "extendedOnly"),
              let input = hello["input"] as? [String], Set(Wire.capabilities).isSubset(of: Set(input)),
              let caps = hello["videoCaps"] as? [[String: Any]], !caps.isEmpty, caps.count <= 16
        else { throw SenderError("Receiver does not support the authenticated extended-display profile") }
        supportedInput = Set(input)
        frameAck = hello["frameAck"] == nil ? false : try Wire.boolean(hello, "frameAck")
        let device = Self.sanitizeLabel(hello["device"] as? String)
        deviceName = device.isEmpty ? "LOCachy" : device
        hostName = Self.sanitizeLabel(hello["host"] as? String)
        machineModel = Self.sanitizeLabel(hello["model"] as? String)
        hostID = Self.sanitizeHostID(hello["hostId"] as? String ?? hello["hostid"] as? String)
            ?? Self.sanitizeHostID(discoveredHostID)
        let grantIdentity = Self.sanitizePeerIdentity(hello["peerIdentity"] as? String)
        let grantCodeRaw = (hello["peerKey"] as? String) ?? (hello["peerCode"] as? String)
        if let grantIdentity, let grantCodeRaw, !grantCodeRaw.isEmpty, grantCodeRaw.utf8.count <= 64 {
            peerGrantIdentity = grantIdentity
            peerGrantCode = grantCodeRaw
        } else {
            peerGrantIdentity = nil
            peerGrantCode = nil
        }
        let panel = hello["panel"] as? [String: Any] ?? hello
        width = try Wire.integer(panel, panel["width"] == nil ? "pixelsWide" : "width", Wire.sides)
        height = try Wire.integer(panel, panel["height"] == nil ? "pixelsHigh" : "height", Wire.sides)
        _ = try Wire.number(panel, "scale", Wire.scales)
        // Enable HiDPI (@2x) for any mainstream panel resolution; Capture.swift's
        // MetalPerformanceShaders scaler handles arbitrary ratios cleanly.
        scale = (max(width, height) >= 640 && min(width, height) >= 480) ? 2 : 1
        // VirtualCanvasSizing rounds to even points; capture verifies the
        // resulting mode and the receiver reads the real size from the SPS.
        guard width * height <= Wire.maxPixels else { throw SenderError("Panel is too large") }
        // The receiver always sends displayMaxFrameRate, but absence means the
        // legacy 60 Hz contract. H.264 level 5.2 caps macroblocks per second,
        // so only H.264 lowers its rate via Panel.h264SafeRate.
        let requestedRate = hello["displayMaxFrameRate"] == nil ? 60
            : try Wire.integer(hello, "displayMaxFrameRate", Wire.frameRates)
        let panelW = width, panelH = height
        let baseFps = min(Self.virtualDisplayRate, requestedRate)
        let priority = ["hevc444", "hevc", "hevc420", "h264"]
        var negotiatedCodec: String?
        var negotiatedFps = baseFps
        for candidate in priority {
            let candidateFps = candidate == "h264"
                ? Panel.h264SafeRate(width: panelW, height: panelH, requested: baseFps)
                : baseFps
            let covered = caps.contains { capability in
                guard capability["codec"] as? String == candidate else { return false }
                for (key, required) in [("maxWidth", panelW), ("maxHeight", panelH),
                                        ("maxFramesPerSecond", candidateFps), ("maxFrameRate", candidateFps)] {
                    if capability[key] != nil {
                        guard let maximum = try? Wire.integer(capability, key, 1...Int.max),
                              maximum >= required else { return false }
                    }
                }
                return true
            }
            if covered {
                negotiatedCodec = candidate
                negotiatedFps = candidateFps
                break
            }
        }
        guard let selectedCodec = negotiatedCodec else {
            let offered = caps.compactMap { $0["codec"] as? String }
            if offered.contains(where: { priority.contains($0) }) {
                throw SenderError("Panel exceeds the offered decoder envelope")
            }
            throw SenderError("Receiver does not offer a supported video codec")
        }
        codec = selectedCodec
        fps = negotiatedFps
    }
}

// What one connection to a receiver is for: this Mac fills its display, or
// shows its screen in a window. A receiver in send mode takes the cable's
// session code for nothing but remembering this Mac.
enum SessionRole: CaseIterable {
    case display, view, pairing

    // Starts a paired PSK identity: this alone tells the receiver which one is wanted.
    var identityPrefix: String { self == .view ? "v" : "p" }
    // Names the connection in the reasons it ends with.
    var label: String {
        switch self {
        case .display: return "Display"
        case .view: return "Screen view"
        case .pairing: return "Pairing connection"
        }
    }
}

// Why a receiver does not, or no longer, let this Mac see its screen.
enum ViewRefusal: String, CaseIterable {
    case off, busy // The reasons of "refused".
    case closing   // "closing": it ended the open view on purpose (its switch is off).

    func words(_ name: String) -> String {
        switch self {
        case .off: return "\(name) does not allow showing its screen at the moment. Press S on its Extended display panel to allow it."
        case .busy: return "Another computer is viewing \(name)."
        case .closing: return "\(name) stopped showing its screen."
        }
    }

    // The reason SecureTransport.onEnd gives for it, and back.
    var endReason: String {
        self == .closing ? "The receiver ended the view" : "The receiver refused to show its screen (\(rawValue))"
    }
    init?(endReason: String) {
        guard let match = Self.allCases.first(where: { $0.endReason == endReason }) else { return nil }
        self = match
    }
}

enum LobbyCommand: Equatable {
    case request, release
    case rememberName(String)

    // The receiver compares request byte for byte, so keys keep the documented order.
    var payload: Data {
        switch self {
        case .request: return Wire.compactJSON(["type": "request"])
        case .release: return Wire.compactJSON(["type": "release"])
        case .rememberName(let name): return Wire.compactJSON(["type": "remember-name", "name": name])
        }
    }
}

// The credential a receiver grants, from a code pairing's "paired" box or a
// cable "remembered" message; both carry the same four fields.
struct PairingResult: Equatable {
    let hostID: String
    let peerID: String
    let psk: Data
    let name: String

    // `marker` is the field naming the object: ("result", "paired") or ("type", "remembered").
    init(_ object: [String: Any], marker: (key: String, value: String)) throws {
        func lowerHex(_ text: String) -> Bool {
            text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
        }
        guard object.count == 5, object[marker.key] as? String == marker.value,
              let host = object["host"] as? String, Wire.validHostID(host),
              let peer = object["peer"] as? String, (16...32).contains(peer.utf8.count), lowerHex(peer),
              let pskHex = object["psk"] as? String, pskHex.utf8.count == PairingCode.bytes * 2,
              let psk = Wire.decodeHex(pskHex),
              let name = Wire.wireName(object["name"], allowEmpty: false)
        else { throw SenderError("The receiver sent an invalid \(marker.value) credential") }
        hostID = host
        peerID = peer
        self.psk = psk
        self.name = name
    }
}

// One phase per authenticated connection. A redial always starts at greeting,
// or at asking for a view.
enum ReceiverSession: Equatable {
    enum Redial: Equatable {
        case released
        case replaced(by: String)

        var detail: String {
            switch self {
            case .released: return "display disconnected"
            case .replaced(let name): return name.isEmpty ? "switched to another host" : "switched to \(name)"
            }
        }
    }

    enum Event: Equatable {
        case held(showing: String)
        case start(Panel)
        case control(Panel)
        case resize
        case redial(Redial)
        case remember
        case remembered(PairingResult)
        case frameShown
        case viewing
        case refused(ViewRefusal)
        case viewControl
        case ignore
    }

    enum ReleaseProgress { case pending, sent, peerClosed }
    case greeting
    case held(showing: String)
    // Held after the receiver asked to remember this session-code connection;
    // `named` once remember-name went out. Hello ends it (the person declined
    // or chose the slot); remembered returns to held.
    case remembering(showing: String, named: Bool)
    case active(Panel)
    case releasing(ReleaseProgress)
    // A view: asked for by the TLS identity and not granted yet, then granted.
    // `held`: a receiver in send mode shows its screen elsewhere and may grant
    // it at any time. It may have to start its screen after viewing, so its
    // keepalive counts from the first streamConfig.
    case asking(held: Bool)
    case viewing(streaming: Bool)
    case ended

    init(role: SessionRole) { self = role == .view ? .asking(held: false) : .greeting }

    // Carries the session's own messages, beyond the lobby.
    var isActive: Bool {
        switch self {
        case .active, .viewing: return true
        default: return false
        }
    }

    // Both ends ping and answer; silence means the peer is gone.
    var keepsAlive: Bool {
        switch self {
        case .active, .viewing(streaming: true): return true
        default: return false
        }
    }

    // A nil storedHostID means the connection authenticated with the cable session code.
    mutating func receive(_ object: [String: Any], storedHostID: String? = nil,
                          role: SessionRole = .display) throws -> Event {
        let type = object["type"] as? String ?? ""
        func name(_ key: String) throws -> String {
            guard object.count == 2, let value = Wire.wireName(object[key], allowEmpty: true) else {
                throw SenderError("Invalid \(type) message: expected a printable \(key) name of at most 64 bytes")
            }
            return value
        }
        switch self {
        case .greeting, .held, .remembering:
            switch type {
            case "held":
                let showing = try name("showing")
                if case .remembering(_, let named) = self {
                    self = .remembering(showing: showing, named: named)
                } else {
                    self = .held(showing: showing)
                }
                return .held(showing: showing)
            case "hello":
                guard role != .pairing else {
                    throw SenderError("The receiver started a display on a connection that is only for pairing")
                }
                let panel = try Panel(hello: object, discoveredHostID: storedHostID)
                self = .active(panel)
                return .start(panel)
            case "remember":
                guard case .held(let showing) = self, object.count == 1, storedHostID == nil else {
                    throw SenderError("Unexpected remember: only a held session-code connection can be remembered, once per request")
                }
                self = .remembering(showing: showing, named: false)
                return .remember
            case "remembered":
                guard case .remembering(let showing, true) = self else {
                    throw SenderError("Unexpected remembered before this Mac sent its name")
                }
                let result = try PairingResult(object, marker: ("type", "remembered"))
                self = .held(showing: showing)
                return .remembered(result)
            default:
                throw SenderError("Expected hello or held from the receiver")
            }
        case .active(let panel):
            switch type {
            case "hello":
                return try Panel(hello: object, discoveredHostID: storedHostID) == panel ? .ignore : .resize
            case "replaced": break
            case "held": throw SenderError("Unexpected held message during an active session")
            case "frameShown":
                guard object.count == 1 else { throw SenderError("Invalid frameShown message: expected no field besides type") }
                return .frameShown
            default: return .control(panel)
            }
        case .releasing:
            guard type == "replaced" else { return .ignore }
        case .asking(let held):
            switch type {
            case "held":
                let showing = object.count == 1 ? "" : try name("showing")
                self = .asking(held: true)
                return .held(showing: showing)
            case "closing" where held && object.count == 1:
                self = .ended
                return .refused(.closing)
            case "viewing":
                guard object.count == 1 else { throw SenderError("Invalid viewing message: expected no field besides type") }
                self = .viewing(streaming: false)
                return .viewing
            case "refused":
                guard object.count == 2, let refusal = (object["reason"] as? String).flatMap(ViewRefusal.init(rawValue:)),
                      refusal != .closing else {
                    throw SenderError("Invalid refused message: expected the reason off or busy")
                }
                self = .ended
                return .refused(refusal)
            default: throw SenderError("Expected viewing, held or refused from the receiver")
            }
        case .viewing:
            if type == "closing" {
                self = .ended
                return .refused(.closing)
            }
            if type == "streamConfig" { self = .viewing(streaming: true) }
            return .viewControl
        case .ended:
            return .ignore
        }
        let by = try name("by")
        self = .ended
        return .redial(.replaced(by: by))
    }

    mutating func send(_ command: LobbyCommand) -> Bool {
        switch (self, command) {
        case (.held, .request), (.remembering, .request): return true
        case (.remembering(let showing, false), .rememberName):
            self = .remembering(showing: showing, named: true)
            return true
        case (.active, .release):
            self = .releasing(.pending)
            return true
        default: return false
        }
    }

    // The receiver closes after processing release. Wait for both the send
    // completion and the peer's EOF instead of racing a redial against release.
    mutating func releaseProgress(_ event: ReleaseProgress) -> Redial? {
        guard case .releasing(let previous) = self else { return nil }
        if (previous == .sent && event == .peerClosed) || (previous == .peerClosed && event == .sent) {
            self = .ended
            return .released
        }
        self = .releasing(event)
        return nil
    }
}

// Which captured picture one session encodes next. The newest picture waits
// while nothing may be encoded (latest wins), and a keyframe request rides
// with the next picture taken. When the receiver acknowledges frames
// (Panel.frameAck), video messages admitted but not yet sent (the caller's
// `inFlight`) and sent but not yet shown stay within Wire.frameWindow;
// without acknowledgements only the caller's own limits apply. The window
// also measures itself (FrameStats), only when a frameShown arrives.
struct FrameWindow<Picture> {
    let acknowledged: Bool
    // When each unacknowledged video message went to the transport, oldest first.
    private var sentAt: [TimeInterval] = []
    var unshown: Int { sentAt.count }
    private(set) var waiting: Picture?
    private(set) var keyframeDue = true

    private struct Period {
        let start: TimeInterval
        var shown = 0, captured = 0, waited = 0
        var roundTripTotal: TimeInterval = 0, roundTripMax: TimeInterval = 0
    }
    // Nil until the first frameShown; frames stopping for a whole period end it.
    private var period: Period?
    private var lastShown: TimeInterval = 0

    init(acknowledged: Bool) { self.acknowledged = acknowledged }

    func hasRoom(inFlight: Int) -> Bool {
        !acknowledged || inFlight + unshown < Wire.frameWindow
    }

    // A newly captured picture; `inFlight` as for hasRoom. Returns true when
    // it replaced one that was still waiting. A picture that meets a full
    // window counts as having waited for it.
    @discardableResult
    mutating func hold(_ picture: Picture, inFlight: Int) -> Bool {
        period?.captured += 1
        if !hasRoom(inFlight: inFlight) { period?.waited += 1 }
        defer { waiting = picture }
        return waiting != nil
    }

    mutating func take() -> (picture: Picture, keyframe: Bool)? {
        guard let picture = waiting else { return nil }
        defer { waiting = nil; keyframeDue = false }
        return (picture, keyframeDue)
    }

    mutating func discardWaiting() { waiting = nil }
    mutating func requestKeyframe() { keyframeDue = true }

    // One video message went to the transport at `now`.
    mutating func sent(at now: TimeInterval) { if acknowledged { sentAt.append(now) } }

    // One frameShown arrived at `now`; one that matches no sent video message
    // is a protocol error that ends the session. Returns the period's numbers
    // once FrameStats.period has passed since it began, then starts the next.
    @discardableResult
    mutating func shown(at now: TimeInterval) throws -> FrameStats? {
        guard !sentAt.isEmpty else {
            throw SenderError(acknowledged
                ? "Receiver sent more frameShown messages than video frames"
                : "Receiver sent frameShown although its hello did not offer frameAck")
        }
        let roundTrip = max(0, now - sentAt.removeFirst())
        defer { lastShown = now }
        // The first frameShown, or the first after none for a whole period,
        // starts a period, so numbers never span a pause.
        guard var current = period, now - lastShown <= FrameStats.period else {
            period = Period(start: now)
            return nil
        }
        current.shown += 1
        current.roundTripTotal += roundTrip
        current.roundTripMax = max(current.roundTripMax, roundTrip)
        let elapsed = now - current.start
        guard elapsed >= FrameStats.period else {
            period = current
            return nil
        }
        period = Period(start: now)
        return FrameStats(fps: Double(current.shown) / elapsed,
                          roundTripAverage: current.roundTripTotal / Double(current.shown),
                          roundTripMax: current.roundTripMax,
                          windowFull: current.captured == 0 ? 0 : Double(current.waited) / Double(current.captured))
    }
}

// One period of live numbers for a receiver that acknowledges frames: pictures
// shown per second, the round trip from a video message handed to the
// transport to its frameShown, and the share of captured pictures that waited
// because the window was full.
struct FrameStats: Equatable {
    static let period: TimeInterval = 10
    let fps: Double
    let roundTripAverage: TimeInterval
    let roundTripMax: TimeInterval
    let windowFull: Double

    var summary: String {
        String(format: "shown %.1f fps, frame round trip avg %.1f ms (max %.1f), window full %.0f%%",
               fps, roundTripAverage * 1000, roundTripMax * 1000, windowFull * 100)
    }

    func line(receiver: String) -> String { "Receiver \(receiver): \(summary)" }

    static func unavailableLine(receiver: String) -> String {
        "Receiver \(receiver) does not acknowledge frames (no frameAck in its hello); frame round-trip numbers are unavailable"
    }
}

// A bounded incremental reader. Failure poisons the stream; no resynchronizing
// through attacker-controlled bytes after a malformed length. At most one
// payload within the limit is held.
struct FrameReader {
    private let limit: Int
    private var header: [UInt8] = []
    // The announced length of the payload being read; 0 while reading a header.
    private var size = 0
    private var payload = Data()
    private var failed = false
    init(limit: Int = Wire.maxControl) { self.limit = limit }

    // Bytes until the header or payload being read is complete.
    var missing: Int { size == 0 ? 4 - header.count : size - payload.count }

    // `receive` gets each payload with indices from 0. One that is the whole
    // chunk is passed on as it is; one split over chunks is copied once.
    mutating func feed(_ chunk: Data, receive: (Data) throws -> Void) throws {
        guard !failed else { throw SenderError("Poisoned frame stream") }
        do {
            var rest = chunk
            while !rest.isEmpty {
                let part = rest.prefix(missing)
                rest = rest.dropFirst(part.count)
                if size == 0 {
                    header.append(contentsOf: part)
                    guard header.count == 4 else { break }
                    let announced = header.reduce(0) { ($0 << 8) | Int($1) }
                    header.removeAll(keepingCapacity: true)
                    guard announced > 0, announced <= limit else { throw SenderError("Invalid frame length") }
                    size = announced
                    continue
                }
                let whole: Data
                if part.count == size {
                    whole = part.startIndex == 0 ? part : Data(part)
                } else {
                    if payload.isEmpty { payload.reserveCapacity(size) }
                    payload.append(part)
                    guard payload.count == size else { break }
                    whole = payload
                    payload = Data()
                }
                size = 0
                try receive(whole)
            }
        } catch { failed = true; header = []; payload = Data(); throw error }
    }
}

// Encodes H.264 AVCC samples as complete Annex-B access units. Keyframes carry
// SPS/PPS. No telemetry prefix: the frozen LOCachy receiver requires 00000001.
enum AnnexB {
    static let start: [UInt8] = [0, 0, 0, 1]
    static func fromAVCC(_ bytes: UnsafeRawBufferPointer, parameterSets: [Data]) -> Data? {
        var output = Data(capacity: bytes.count + parameterSets.reduce(0) { $0 + $1.count + 4 })
        for set in parameterSets where !set.isEmpty { output.append(contentsOf: start); output.append(set) }
        var offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 4 else { return nil }
            let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard size > 0, size <= bytes.count - offset else { return nil }
            output.append(contentsOf: start)
            output.append(contentsOf: bytes[offset..<(offset + size)])
            offset += size
        }
        return output.starts(with: start) && output.count <= Wire.maxFrame ? output : nil
    }

    static func fromBlockBuffer(_ block: CMBlockBuffer, parameterSets: [Data]) -> Data? {
        var lengthAtOffset = 0
        var total = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &total, dataPointerOut: &pointer
        ) == kCMBlockBufferNoErr, total > 0, let pointer else { return nil }
        if lengthAtOffset == total {
            return fromAVCC(UnsafeRawBufferPointer(start: pointer, count: total), parameterSets: parameterSets)
        }
        var contiguous = Data(count: total)
        let status: OSStatus = contiguous.withUnsafeMutableBytes { dest in
            guard let base = dest.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: base)
        }
        guard status == kCMBlockBufferNoErr else { return nil }
        return contiguous.withUnsafeBytes { fromAVCC($0, parameterSets: parameterSets) }
    }
}
