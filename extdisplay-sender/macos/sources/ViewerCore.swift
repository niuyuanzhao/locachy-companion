// SPDX-License-Identifier: GPL-3.0-or-later
// The parts of a view (another computer's picture in a window here) that need
// no window, GPU or connection: sizes and their pacing, the messages, access
// units, acknowledgements, the way to the glass, numbers and colour.
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import simd

enum StreamCodec: String {
    case h264, hevc

    // streamConfig names a codec as videoCaps does; the profile is in the parameter sets.
    init?(wire: String) {
        switch wire {
        case "h264": self = .h264
        case "hevc", "hevc420", "hevc444": self = .hevc
        default: return nil
        }
    }
}

enum HEVCChroma: UInt8 {
    case monochrome = 0, yuv420, yuv422, yuv444

    static func read(_ format: CMVideoFormatDescription) -> Self? {
        let atoms = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord: byte 16 ends in chromaFormat.
        guard let record = atoms?["hvcC"] as? Data, record.count >= 23, record.first == 1 else { return nil }
        return Self(rawValue: record[record.startIndex + 16] & 3)
    }

    var label: String {
        switch self {
        case .monochrome: return "4:0:0"
        case .yuv420: return "4:2:0"
        case .yuv422: return "4:2:2"
        case .yuv444: return "4:4:4"
        }
    }
}

struct PixelSize: Equatable, Hashable, CustomStringConvertible {
    let width: Int
    let height: Int
    var description: String { "\(width) x \(height)" }
}

// One CoreGraphics display mode entry, extracted so panel-scale detection is testable without AppKit.
struct DisplayModeSample: Equatable {
    static let nativeFlag: UInt32 = 0x0200_0000    // kDisplayModeNativeFlag
    static let stretchedFlag: UInt32 = 0x0000_0800 // kDisplayModeStretchedFlag

    let pointsWidth: Int
    let pointsHeight: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let ioFlags: UInt32

    var isNativePanel: Bool {
        pixelWidth > 0 && pixelHeight > 0
            && (ioFlags & Self.nativeFlag) != 0
            && (ioFlags & Self.stretchedFlag) == 0
    }
}

// Pixels per AppKit point for a viewer window on one macOS display.
// On a scaled display (for example a 3840x2160 panel set to 3008x1692 HiDPI,
// where macOS allocates a 6016x3384 2x backing buffer and downscales it),
// capping the density to the physical panel avoids asking the LOCachy computer
// to render and encode pixels that macOS immediately discards.
struct ScreenScale: Equatable {
    let factor: Double
    let factorX: Double
    let factorY: Double
    let backingScale: Double
    let panelPixels: PixelSize?
    var capped: Bool { factor < backingScale - 1e-4 }

    static func unscaled(_ backingScale: Double) -> ScreenScale {
        let safe = backingScale.isFinite && backingScale > 0 ? backingScale : 1
        return ScreenScale(factor: safe, factorX: safe, factorY: safe, backingScale: safe, panelPixels: nil)
    }

    // Native panel dimensions from unambiguous kDisplayModeNativeFlag modes.
    // Multiple native modes that differ only by refresh rate, HiDPI/1x, or a
    // notched display's full vs below-camera height resolve to the largest panel
    // size when it dominates every other candidate; conflicting sizes return nil.
    static func nativePanel(from modes: [DisplayModeSample]) -> PixelSize? {
        let candidates = Set(modes.filter(\.isNativePanel).map { PixelSize(width: $0.pixelWidth, height: $0.pixelHeight) })
        guard let largest = candidates.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        return candidates.allSatisfy { largest.width >= $0.width && largest.height >= $0.height } ? largest : nil
    }

    static func resolve(framePoints: CGSize, backingScale: Double, modes: [DisplayModeSample], rotationDegrees: Double = 0) -> ScreenScale {
        let backing = backingScale.isFinite && backingScale > 0 ? backingScale : 1
        guard framePoints.width > 0, framePoints.height > 0, var panel = nativePanel(from: modes) else {
            return ScreenScale(factor: backing, factorX: backing, factorY: backing, backingScale: backing, panelPixels: nil)
        }
        // Only swap when the display is rotated 90/270 degrees AND the native mode
        // dimensions have not already been rotated by CoreGraphics to match framePoints.
        let rotated = Int(rotationDegrees.rounded()) % 180 != 0
        if rotated && (panel.width > panel.height) != (framePoints.width > framePoints.height) {
            panel = PixelSize(width: panel.height, height: panel.width)
        }
        let physX = Double(panel.width) / Double(framePoints.width)
        let physY = Double(panel.height) / Double(framePoints.height)
        guard physX.isFinite, physX > 0, physY.isFinite, physY > 0 else {
            return ScreenScale(factor: backing, factorX: backing, factorY: backing, backingScale: backing, panelPixels: panel)
        }
        let effX = min(backing, physX), effY = min(backing, physY)
        let snapX = abs(effX - backing) < 1e-4 ? backing : effX
        let snapY = abs(effY - backing) < 1e-4 ? backing : effY
        let effective = min(snapX, snapY)
        return ScreenScale(factor: effective, factorX: snapX, factorY: snapY, backingScale: backing, panelPixels: panel)
    }

    func pixels(for points: CGSize) -> CGSize {
        CGSize(width: (points.width * factorX).rounded(), height: (points.height * factorY).rounded())
    }

    // WindowServer backing pixels for a view on this display.
    func backingPixels(for points: CGSize) -> CGSize {
        CGSize(width: (points.width * backingScale).rounded(), height: (points.height * backingScale).rounded())
    }

    // Metal drawable dimensions and per-axis stream-to-drawable upscale factors.
    // On a scaled display (e.g. a 3840x2160 panel at 3008x1692 with 6016x3384 2x
    // WindowServer backing), macOS composites even full-screen layers through the
    // scaled desktop buffer. Targeting exact WindowServer backing pixels in Metal
    // and upscaling the physical-resolution stream locked to the global physical
    // LCD grid eliminates both WindowServer's bilinear resample and subpixel phase
    // smear while keeping the remote GPU at physical panel pixels.
    func drawablePixels(for points: CGSize) -> CGSize {
        capped ? backingPixels(for: points) : pixels(for: points)
    }

    var drawableUpscale: CGSize {
        capped ? CGSize(width: backingScale / factorX, height: backingScale / factorY) : CGSize(width: 1, height: 1)
    }

    // View top-left in global WindowServer backing pixels of `screenFrame`,
    // with Y increasing downward to match Metal's [[position]] coordinates.
    func globalBackingOrigin(contentScreenRect: CGRect, screenFrame: CGRect) -> CGPoint {
        CGPoint(x: ((contentScreenRect.minX - screenFrame.minX) * backingScale).rounded(),
                y: ((screenFrame.maxY - contentScreenRect.maxY) * backingScale).rounded())
    }

    // Subpixel phase offset in physical-panel pixels (in [-0.5, +0.5)) so stream
    // pixel s lands on exact global physical pixel round(origin * ratio) + s
    // after macOS's DCP downscales the global backing buffer to the panel.
    func physicalPhaseOffset(forBackingOrigin origin: CGPoint) -> CGPoint {
        guard capped else { return .zero }
        let rx = factorX / backingScale, ry = factorY / backingScale
        let gx = Double(origin.x) * rx, gy = Double(origin.y) * ry
        return CGPoint(x: gx - floor(gx + 0.5), y: gy - floor(gy + 0.5))
    }

    func pixelPoint(for topLeftPoint: CGPoint) -> CGPoint {
        CGPoint(x: topLeftPoint.x * factorX, y: topLeftPoint.y * factorY)
    }

    func points(for pixels: CGSize) -> CGSize {
        CGSize(width: pixels.width / factorX, height: pixels.height / factorY)
    }

    // Choose a point dimension for an even target pixel count that survives
    // AppKit integer-point window sizing without wobbling on round-trip.
    func contentPoints(for size: StreamSize) -> CGSize {
        func axis(_ target: Int, _ scale: Double) -> Double {
            let exact = Double(target) / scale
            let lo = floor(exact), hi = ceil(exact)
            if lo == hi { return exact }
            let fit: (Double) -> Int = { max(Wire.sides.lowerBound, min(Int(($0 * scale).rounded()), Wire.sides.upperBound)) & ~1 }
            let loMatch = fit(lo) == target, hiMatch = fit(hi) == target
            if loMatch && hiMatch { return abs(lo - exact) <= abs(hi - exact) ? lo : hi }
            if hiMatch { return hi }
            if loMatch { return lo }
            return exact.rounded()
        }
        return CGSize(width: axis(size.width, factorX), height: axis(size.height, factorY))
    }

    // Maximum content size in points that never produces more pixels than `limit`.
    func maxContentPoints(for limit: StreamLimit) -> CGSize {
        CGSize(width: floor(Double(limit.width) / factorX), height: floor(Double(limit.height) / factorY))
    }
}

struct StreamSize: Equatable, CustomStringConvertible {
    let width: Int
    let height: Int
    var description: String { "\(width) x \(height)" }

    // The nearest size the stream can have that is not larger: even sides, within the limits.
    init(fitting width: Int, _ height: Int) {
        func side(_ value: Int, _ limit: Int) -> Int { max(Wire.sides.lowerBound, min(value, limit)) & ~1 }
        self.width = side(width, Wire.sides.upperBound)
        self.height = side(height, min(Wire.sides.upperBound, Wire.maxPixels / self.width))
    }

    // A typed size is taken as it is or refused with the reason, never changed.
    init(typed width: String, _ height: String, within limit: StreamLimit? = nil, of name: String = "") throws {
        func side(_ text: String, _ name: String) throws -> Int {
            guard let value = Int(text.trimmingCharacters(in: .whitespaces)), Wire.sides.contains(value),
                  value.isMultiple(of: 2) else {
                throw SenderError("The \(name) must be an even number of pixels from \(Wire.sides.lowerBound) to \(Wire.sides.upperBound).")
            }
            return value
        }
        self.width = try side(width, "width")
        self.height = try side(height, "height")
        guard self.width * self.height <= Wire.maxPixels else {
            throw SenderError("\(self) has more than the \(Wire.maxPixels) pixels a stream can carry.")
        }
        if let limit, !limit.holds(self.width, self.height) {
            throw SenderError("\(self) is larger than \(name)'s GPU encodes, which is \(limit) at most.")
        }
    }

    // How much of a view the picture covers, from the top left, in the screen's
    // pixels: one on one. Only in a view larger than the other computer encodes,
    // which is a full screen, it is enlarged, as far as its proportions allow.
    // The pixel or two that even sides cost are stretched away.
    func shown(in view: CGSize, limit: StreamLimit?) -> CGSize {
        let own = CGSize(width: width, height: height)
        let factor = min(view.width / own.width, view.height / own.height)
        guard let limit, !limit.holds(Int(view.width), Int(view.height)), factor > 1 else { return own }
        func side(_ own: Double, _ view: Double) -> Double { view - own * factor < 3 * factor ? view : own * factor }
        return CGSize(width: side(own.width, view.width), height: side(own.height, view.height))
    }

    // For the menu and the log: the size, and why it is no larger.
    func words(_ limit: StreamLimit?) -> String {
        limit?.isReached(by: self) == true ? "\(self), the most its GPU encodes" : description
    }
}

// The largest sides the other computer's GPU encodes, from welcome. Without
// them (an older LOCachy) only what a stream can carry is the limit.
struct StreamLimit: Equatable, CustomStringConvertible {
    let width: Int
    let height: Int
    var description: String { "\(width) x \(height)" }

    func holds(_ width: Int, _ height: Int) -> Bool { width <= self.width && height <= self.height }
    func isReached(by size: StreamSize) -> Bool { !holds(size.width + 2, size.height + 2) }
}

// What the viewer asks for, in hello and then in displayConfig.
struct DisplayRequest: Equatable {
    var size: StreamSize
    let scale: Double
    let rate: Int

    init(size: StreamSize, scale: Double, rate: Int) {
        self.size = size
        self.scale = min(Wire.scales.upperBound, max(Wire.scales.lowerBound, scale))
        self.rate = min(Wire.frameRates.upperBound, max(Wire.frameRates.lowerBound, rate))
    }

    // More than the other computer encodes becomes the most of the same
    // proportions. The scale follows, so that everything in the enlarged picture
    // keeps its size; the other computer reduces a request in the same way.
    func within(_ limit: StreamLimit?) -> DisplayRequest {
        guard let limit, !limit.holds(size.width, size.height) else { return self }
        let factor = min(Double(limit.width) / Double(size.width), Double(limit.height) / Double(size.height))
        let most = StreamSize(fitting: Int((Double(size.width) * factor).rounded()), Int((Double(size.height) * factor).rounded()))
        return DisplayRequest(size: most, scale: scale * Double(most.width) / Double(size.width), rate: rate)
    }

    var fields: [String: Any] {
        ["pixelsWide": size.width, "pixelsHigh": size.height, "scale": scale, "displayMaxFrameRate": rate]
    }
    var message: [String: Any] { fields.merging(["type": "displayConfig"]) { $1 } }
}

// One request at a time: every one is answered by one streamConfig, and only
// that answer lets the next one go. In between, only the newest waits.
struct RequestPacer {
    private(set) var asked: DisplayRequest? // The last one sent; hello is the first.
    private(set) var unanswered = false
    private(set) var waiting: DisplayRequest?
    var negotiated = false // welcome carried displayConfig.

    mutating func hello(_ request: DisplayRequest) {
        asked = request
        unanswered = true
    }

    // welcome named the limit: what was asked for before is answered within it,
    // so the same request is not sent again in that form.
    mutating func keep(within limit: StreamLimit?) {
        asked = asked?.within(limit)
        waiting = waiting?.within(limit)
    }

    // Returns the request to send now, if any.
    mutating func want(_ request: DisplayRequest) -> DisplayRequest? {
        waiting = request
        return next()
    }

    // A streamConfig came. A smaller size than asked is the sender's limit, so
    // the granted size counts as what was asked and is not requested again.
    mutating func answered(_ size: StreamSize) -> DisplayRequest? {
        unanswered = false
        if waiting == asked { waiting = nil }
        asked?.size = size
        return next()
    }

    // The stream is as asked, and nothing else is under way.
    func satisfied(_ request: DisplayRequest) -> Bool { !unanswered && waiting == nil && asked == request }

    private mutating func next() -> DisplayRequest? {
        guard asked != nil, !unanswered, let request = waiting else { return nil }
        waiting = nil
        guard negotiated, request != asked else { return nil }
        asked = request
        unanswered = true
        return request
    }
}

struct StreamConfig: Equatable {
    let codec: StreamCodec
    let size: StreamSize
    let rate: Int

    init(_ object: [String: Any]) throws {
        guard let name = object["codec"] as? String, let codec = StreamCodec(wire: name) else {
            throw SenderError("The stream uses an unknown codec")
        }
        self.codec = codec
        let sides = 1...Wire.sides.upperBound
        let width = try Wire.integer(object, "width", sides), height = try Wire.integer(object, "height", sides)
        size = StreamSize(fitting: width, height)
        guard size.width == width, size.height == height else {
            throw SenderError("The stream has an unusable size (\(width) x \(height))")
        }
        rate = try Wire.integer(object, "framesPerSecond", Wire.frameRates)
    }
}

struct PointerLock {
    let locked: Bool

    init?(_ object: [String: Any]) throws {
        guard object["type"] as? String == "pointerLock" else { return nil }
        guard object.count == 2 else {
            throw SenderError("Invalid pointerLock message: expected type and locked")
        }
        locked = try Wire.boolean(object, "locked")
    }
}

// Only a user-initiated release suppresses capture for the rest of a lock.
struct PointerCaptureState {
    enum Mode: Equatable { case none, automatic, manual }

    private(set) var canCapture = false
    private(set) var takesInput = false
    private(set) var pointerInside = false
    private(set) var liveResize = false
    private(set) var remoteLocked = false
    private(set) var mode = Mode.none
    private(set) var suppressed = false

    var captured: Bool { mode != .none }
    var canToggle: Bool { captured || captureAvailable }
    private var captureAvailable: Bool { canCapture && takesInput && !liveResize }

    mutating func setRemoteLocked(_ locked: Bool) {
        guard locked != remoteLocked else { return }
        remoteLocked = locked
        suppressed = false
        reconcile()
    }

    mutating func toggleManual() {
        if captured {
            mode = .none
            suppressed = remoteLocked
        } else if captureAvailable {
            suppressed = false
            mode = remoteLocked ? .automatic : .manual
        }
    }

    mutating func setTakesInput(_ on: Bool) {
        takesInput = on
        reconcile()
    }

    mutating func setLiveResize(_ on: Bool) {
        liveResize = on
        reconcile()
    }

    mutating func setPointerInside(_ on: Bool) {
        pointerInside = on
        if on { reconcile() }
    }

    mutating func setCanCapture(_ on: Bool) {
        canCapture = on
        if !on { suppressed = false }
        reconcile()
    }

    mutating func endSession() {
        remoteLocked = false
        suppressed = false
        mode = .none
    }

    private mutating func reconcile() {
        if !captureAvailable || (mode == .automatic && !remoteLocked) {
            mode = .none
        } else if mode == .none && pointerInside && remoteLocked && !suppressed {
            mode = .automatic
        }
    }
}

// Gamepad snapshots use Linux evdev directions: right and down are positive.
struct GamepadState: Equatable {
    static let maxControllers = 4
    static let neutral = GamepadState(buttons: 0, lx: 0, ly: 0, rx: 0, ry: 0, lt: 0, rt: 0, hx: 0, hy: 0)

    // The wire's bit order, independent of the markings on the controller.
    enum Button: Int, CaseIterable {
        case south, east, west, north, leftShoulder, rightShoulder, select, start, home, leftThumb, rightThumb
        var mask: UInt16 { 1 << rawValue }
    }

    var buttons: UInt16
    var lx, ly, rx, ry, lt, rt: Int16
    var hx, hy: Int8

    static func stick(_ value: Float, invert: Bool = false) -> Int16 {
        guard value.isFinite else { return 0 }
        let clamped = min(1, max(-1, invert ? -value : value))
        return Int16((clamped * (clamped < 0 ? 32768 : 32767)).rounded())
    }

    static func trigger(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16((min(1, max(0, value)) * 32767).rounded())
    }

    static func hat(negative: Bool, positive: Bool) -> Int8 {
        (positive ? 1 : 0) - (negative ? 1 : 0)
    }

    // GameController axes increase up; quantize both sticks into the wire's axes.
    static func snapshot(buttons: UInt16, left: (x: Float, y: Float), right: (x: Float, y: Float),
                         triggers: (left: Float, right: Float), hx: Int8, hy: Int8) -> Self {
        GamepadState(buttons: buttons,
                     lx: stick(left.x), ly: stick(left.y, invert: true),
                     rx: stick(right.x), ry: stick(right.y, invert: true),
                     lt: trigger(triggers.left), rt: trigger(triggers.right), hx: hx, hy: hy)
    }

    func message(id: Int) -> [String: Any] {
        ["type": "gamepadState", "id": id, "buttons": Int(buttons),
         "lx": Int(lx), "ly": Int(ly), "rx": Int(rx), "ry": Int(ry),
         "lt": Int(lt), "rt": Int(rt), "hx": Int(hx), "hy": Int(hy)]
    }

    static func connectMessage(id: Int, connected: Bool, rumble: Bool) -> [String: Any] {
        var object: [String: Any] = ["type": "gamepad", "id": id, "connected": connected]
        if connected { object["rumble"] = rumble }
        return object
    }
}

struct GamepadRumble: Equatable {
    let id, strong, weak, durationMs: Int

    init?(_ object: [String: Any]) throws {
        guard object["type"] as? String == "gamepadRumble" else { return nil }
        id = try Wire.integer(object, "id", 0...(GamepadState.maxControllers - 1))
        let range = 0...Int(UInt16.max)
        strong = try Wire.integer(object, "strong", range)
        weak = try Wire.integer(object, "weak", range)
        durationMs = try Wire.integer(object, "duration", range)
    }
}

// Digital edges cannot be dropped. Analog-only backpressure retains the most
// recent snapshot per slot, not a sequence of intermediate positions.
struct GamepadQueue {
    private var lastSent = [GamepadState?](repeating: nil, count: GamepadState.maxControllers)
    private var waiting = [GamepadState?](repeating: nil, count: GamepadState.maxControllers)
    var hasPending: Bool { waiting.contains { $0 != nil } }

    mutating func add(_ state: GamepadState, id: Int, offer: ([String: Any]) -> Bool, send: ([String: Any]) -> Void) {
        let previous = lastSent[id] ?? .neutral
        waiting[id] = state == previous ? nil : state
        if state.buttons != previous.buttons || state.hx != previous.hx || state.hy != previous.hy {
            flush(send)
        } else if waiting[id] != nil {
            drain(offer)
        }
    }

    mutating func drain(_ offer: ([String: Any]) -> Bool) {
        for id in waiting.indices {
            guard let state = waiting[id] else { continue }
            guard offer(state.message(id: id)) else { return }
            lastSent[id] = state
            waiting[id] = nil
        }
    }

    mutating func flush(_ send: ([String: Any]) -> Void) {
        drain { send($0); return true }
    }

    // Discard any unsent motion on focus loss; even an analog-only release is reliable.
    mutating func neutralize(_ id: Int, send: ([String: Any]) -> Void) {
        waiting[id] = nil
        guard let last = lastSent[id], last != .neutral else { return }
        lastSent[id] = .neutral
        send(GamepadState.neutral.message(id: id))
    }

    mutating func remove(_ id: Int) {
        waiting[id] = nil
        lastSent[id] = nil
    }
}

// The messages both ends agree on before the first picture, and what they agreed.
struct ViewerProfile: Equatable {
    static let optionalInput = ["capsLock", "screenState", "motion", "gamepad", "pointerLock"]

    let input: Set<String>
    let displayConfig: Bool
    let limit: StreamLimit?
    let sound: Bool

    static func hello(_ request: DisplayRequest, videoCaps: [String], host: String) -> [String: Any] {
        let side = Wire.sides.upperBound
        return request.fields.merging([
            "type": "hello", "pv": 3, "locachy": 1, "device": "Mac", "host": host,
            "extendedOnly": true, "frameAck": true, "displayConfig": true,
            "panel": ["pixelsWide": request.size.width, "pixelsHigh": request.size.height, "scale": request.scale] as [String: Any],
            "maxEncodeWide": side, "maxEncodeHigh": side,
            "videoCaps": videoCaps.map {
                ["codec": $0, "maxWidth": side, "maxHeight": side, "maxFrameRate": request.rate] as [String: Any]
            },
            "input": Wire.capabilities + optionalInput,
            "audio": [SoundMessage.format]
        ]) { $1 }
    }

    init(welcome object: [String: Any]) throws {
        guard try Wire.integer(object, "locachy", 1...1) == 1, try Wire.boolean(object, "extended"),
              let input = object["input"] as? [String], Set(Wire.capabilities).isSubset(of: Set(input)) else {
            throw SenderError("The other computer answered with an incompatible profile")
        }
        self.input = Set(input)
        displayConfig = object["displayConfig"] == nil ? false : try Wire.boolean(object, "displayConfig")
        limit = object["maxEncodeWide"] == nil && object["maxEncodeHigh"] == nil ? nil
            : StreamLimit(width: try Wire.integer(object, "maxEncodeWide", Wire.sides),
                          height: try Wire.integer(object, "maxEncodeHigh", Wire.sides))
        sound = object["audio"] as? String == SoundMessage.format
    }
}

// How far a view has come. `held`: a computer in send mode has not chosen this
// Mac; with a name, that computer sees its screen. It comes before every
// `waiting` there, usually for a moment only.
enum ViewState: Equatable {
    case connecting, held(String), waiting, showing, locked, ended(String)

    // After a broken link the receiver may still hold this Mac's last view and name this Mac itself.
    init(heldFor name: String, thisMac: String) { self = .held(name == thisMac ? "" : name) }

    // There is something to see: only this clears the reconnect backoff and the
    // reason why the last connection ended.
    var works: Bool { self == .showing || self == .locked }

    // Its window has nothing to wait for here at the moment.
    var isElsewhere: Bool {
        if case .held(let name) = self { return !name.isEmpty }
        return false
    }

    // For the menu; `reason` is why the last connection ended.
    func words(reason: String?) -> String {
        switch self {
        case .showing: return "its screen is open"
        case .locked: return "its screen is locked"
        case .held(let name) where !name.isEmpty: return "showing its screen on \(name)"
        case .held: return reason ?? "waiting to be chosen there"
        case .connecting: return reason ?? "connecting to its screen…"
        case .waiting, .ended: return reason ?? "waiting for its picture…"
        }
    }
}

// Why there is no desktop to show at the moment ("unavailable", the last
// message before the connection ends). The view goes on waiting.
enum ViewUnavailable: String {
    case gaming, stopped

    func words(_ name: String) -> String {
        switch self {
        case .gaming: return "\(name) is running a gaming session on its own screens."
        case .stopped: return "\(name)'s desktop ended or could not start."
        }
    }
}

// Exactly one frameShown per video message, in the order they came, once that
// picture was presented or dropped. Pictures are presented in order, but one
// can be dropped (a decoding error) while an earlier one still waits for the
// screen, so a message is acknowledged only after all before it.
// The sender reads the delay from capture to glass off them, and has only as
// many pictures under way as that delay needs, 2 to 16: an acknowledgement
// before the glass would hide the wait there, and one after it costs no rate.
// While nobody can see the window they are held back: with that many under way
// the sender stops encoding and sending until they come. Neither end has a
// deadline for them; pings go on.
struct FrameLedger {
    private(set) var received = 0
    private(set) var acknowledged = 0
    private(set) var paused = false
    private var settled = 0 // Presented or dropped, with everything before it.
    private var dropped = Set<Int>()

    mutating func receive() -> Int {
        received += 1
        return received
    }

    // Both return how many frameShown are due now; 0 for what was already settled.
    mutating func drop(_ id: Int) -> Int {
        guard id > settled, id <= received else { return 0 }
        dropped.insert(id)
        return due()
    }

    // A presented picture also settles everything before it: it replaced that.
    mutating func present(_ id: Int) -> Int {
        guard id > settled, id <= received else { return 0 }
        settled = id
        dropped = dropped.filter { $0 > id }
        return due()
    }

    // The window is hidden, or the display asleep.
    mutating func pause() { paused = true }

    // It can be seen again. Nothing sent so far is still to be reported: a
    // hidden window presents nothing, and the last picture is drawn again.
    mutating func resume() -> Int {
        guard paused else { return 0 }
        paused = false
        return received > settled ? present(received) : due()
    }

    private mutating func due() -> Int {
        while dropped.remove(settled + 1) != nil { settled += 1 }
        guard !paused else { return 0 }
        defer { acknowledged = settled }
        return settled - acknowledged
    }
}

// Drawn pictures reach the glass one at each refresh, in the order they were
// drawn. When two come at once after a hiccup the second waits a refresh
// longer, and so does every one after it for as long as they come at the
// screen's rate. Leaving one out takes that wait away.
struct GlassQueue {
    // Late pictures in a row before one is left out: more than the two that
    // can still be on their way, so that the last one tells whether it helped.
    static let patience = 3

    private var shortest: TimeInterval? // From drawing to the glass.
    private var late = 0
    private var tried: TimeInterval? // How long it took when one was left out for the last time.
    private var leaving = false

    // A picture reached the glass. `behind`: when it was drawn another one had not.
    mutating func reached(after delay: TimeInterval, behind: Bool, refresh: TimeInterval) {
        // The wait for the refresh itself is up to one refresh. A twentieth less, because the two clocks drift.
        let long = shortest.map { delay > $0 + 0.95 * refresh } ?? false
        guard behind, long else {
            // With nothing in front, a long way is the way: in a window instead of full screen, say.
            shortest = long ? delay : min(shortest ?? delay, delay)
            (late, tried) = (0, nil)
            return
        }
        late += 1
        guard late == Self.patience else { return }
        late = 0
        if let tried, delay > tried - refresh / 2 {
            // It changed nothing, so here too the way itself is longer.
            (shortest, self.tried) = (delay, nil)
        } else {
            (tried, leaving) = (delay, true)
        }
    }

    // Asked for every new picture. True: it gives way to the next one, if that
    // comes in time. After a pause nothing is in front any more, and it does not.
    mutating func leavesOut(behind: Bool) -> Bool {
        defer { leaving = false }
        return leaving && behind
    }
}

// What a view did, for the log. Nothing is timed for it: a period ends with the
// first picture after ten seconds, or with the view.
struct ViewStats {
    static let period: TimeInterval = 10

    struct Numbers: Equatable {
        let seconds: TimeInterval
        let received: Int, shown: Int, dropped: Int
        // From the whole picture received to the glass, and the part of it that decoding took.
        let median: TimeInterval, worst: TimeInterval, decoding: TimeInterval

        var words: String {
            let rate = String(format: "%.1f pictures a second in %.1f s (%d received, %d dropped)",
                              Double(shown) / max(1, seconds), seconds, received, dropped)
            guard shown > 0 else { return rate }
            return rate + String(format: ", received to shown %.1f ms (worst %.1f), decoding %.1f ms",
                                 median * 1000, worst * 1000, decoding * 1000)
        }
    }

    private var start: TimeInterval?
    private var last: TimeInterval = 0
    private var waiting: [Int: TimeInterval] = [:] // Received, and neither shown nor dropped yet.
    private var received = 0, dropped = 0
    private var delays: [TimeInterval] = [], decoding: [TimeInterval] = []

    // Returns the period that this picture ends.
    mutating func receive(_ id: Int, at now: TimeInterval) -> Numbers? {
        var ended: Numbers?
        if let start, now - start >= Self.period {
            // A pause belongs to no period.
            ended = numbers(until: now - last < 1 ? now : last)
        }
        if start == nil { start = now }
        last = max(last, now)
        received += 1
        waiting[id] = now
        return ended
    }

    mutating func decoded(in time: TimeInterval) { decoding.append(time) }

    mutating func show(_ id: Int, at time: TimeInterval) {
        guard let came = waiting.removeValue(forKey: id) else { return } // Drawn again.
        delays.append(max(0, time - came))
        last = max(last, time)
    }

    mutating func drop(_ id: Int) { if waiting.removeValue(forKey: id) != nil { dropped += 1 } }

    // The window was hidden: what was under way has no delay to speak of.
    mutating func hidden() {
        dropped += waiting.count
        waiting = [:]
    }

    mutating func finish() -> Numbers? {
        guard start != nil else { return nil }
        hidden()
        return numbers(until: last)
    }

    private mutating func numbers(until end: TimeInterval) -> Numbers {
        func median(_ values: [TimeInterval]) -> TimeInterval { values.isEmpty ? 0 : values.sorted()[values.count / 2] }
        let result = Numbers(seconds: end - (start ?? end), received: received, shown: delays.count, dropped: dropped,
                             median: median(delays), worst: delays.max() ?? 0, decoding: median(decoding))
        (start, received, dropped, delays, decoding) = (nil, 0, 0, [], [])
        return result
    }
}

// One video message as VideoToolbox takes it: the parameter sets apart, every
// other NAL unit after its four-byte length.
struct AccessUnit: Equatable {
    static let prefixMax = 256 // EXTDISPLAY_PREFIX_MAX: telemetry before the first start code.
    static let soundMagic = Data("LAU1".utf8)

    var parameterSets: [Data] = [] // H.264 SPS, PPS; HEVC VPS, SPS, PPS; in stream order.
    var sample = Data()
    var keyframe = false

    static func isSound(_ payload: Data) -> Bool { payload.starts(with: soundMagic) }

    init?(_ payload: Data, codec: StreamCodec) {
        let units = Self.split(payload)
        guard !units.isEmpty else { return nil }
        sample.reserveCapacity(payload.count + units.count)
        for unit in units {
            let type = codec == .h264 ? payload[unit.lowerBound] & 0x1f : payload[unit.lowerBound] >> 1 & 0x3f
            switch (codec, type) {
            case (.h264, 7), (.h264, 8), (.hevc, 32...34):
                parameterSets.append(payload.subdata(in: unit))
                continue
            case (.h264, 9), (.hevc, 35): continue // Access unit delimiters mean nothing in a sample.
            case (.h264, 5), (.hevc, 16...21): keyframe = true // IDR; every HEVC random access type.
            default: break
            }
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { sample.append(contentsOf: $0) }
            sample.append(payload[unit])
        }
        guard !sample.isEmpty else { return nil }
    }

    // The NAL units of an Annex-B payload, without start codes. None when it
    // does not begin with a start code after an optional prefix.
    static func split(_ payload: Data) -> [Range<Int>] {
        payload.withUnsafeBytes { bytes -> [Range<Int>] in
            let count = bytes.count, base = payload.startIndex
            var found: [Range<Int>] = []
            var begin: Int? // Of the unit being scanned.
            var at = 0
            while at + 2 < count {
                let third = bytes[at + 2]
                if third > 1 { at += 3; continue }
                guard third == 1, bytes[at] == 0, bytes[at + 1] == 0 else { at += 1; continue }
                if let begin {
                    var end = at
                    while end > begin, bytes[end - 1] == 0 { end -= 1 } // Trailing zeros belong to no unit.
                    guard end > begin else { return [] }
                    found.append(base + begin..<base + end)
                } else {
                    let start = at > 0 && bytes[at - 1] == 0 ? at - 1 : at
                    guard start <= prefixMax, start == 0 || bytes[0] == UInt8(ascii: "{") else { return [] }
                }
                begin = at + 3
                at += 3
            }
            guard let begin, begin < count else { return [] }
            found.append(base + begin..<base + count)
            return found
        }
    }
}

// Y'CbCr to RGB as the shader applies it: matrix * (sample - offset). Its
// memory layout is the shader's struct Colour.
struct ColourMatrix: Equatable {
    enum Standard { case bt709, bt601, bt2020 }

    var matrix: simd_float3x3
    var offset: SIMD3<Float>
    var chromaScale: SIMD2<Float> // Chroma samples per picture pixel.
    var chromaOffset: SIMD2<Float> // Phase in Metal pixel coordinates.

    init(_ standard: Standard, fullRange: Bool, chromaScale: SIMD2<Float>, chromaLocation: String? = nil) {
        let red: Float, blue: Float
        switch standard {
        case .bt709: (red, blue) = (0.2126, 0.0722)
        case .bt601: (red, blue) = (0.299, 0.114)
        case .bt2020: (red, blue) = (0.2627, 0.0593)
        }
        let green = 1 - red - blue
        // Limited range: 219 luma and 224 chroma steps of 255.
        let luma: Float = fullRange ? 1 : 255 / 219, chroma: Float = fullRange ? 1 : 255 / 224
        matrix = simd_float3x3(columns: (
            SIMD3(luma, luma, luma),
            SIMD3(0, -2 * blue * (1 - blue) / green, 2 * (1 - blue)) * chroma,
            SIMD3(2 * (1 - red), -2 * red * (1 - red) / green, 0) * chroma))
        offset = SIMD3(fullRange ? 0 : 16, 128, 128) / 255
        self.chromaScale = chromaScale
        chromaOffset = Self.chromaOffset(for: chromaScale, location: chromaLocation)
    }

    static func chromaOffset(for scale: SIMD2<Float>, location: String?) -> SIMD2<Float> {
        guard scale != SIMD2(1, 1) else { return .zero }
        // Metal texel centers are i + 0.5. Moving a sample half a luma pixel
        // from the centered grid gives the opposite quarter-texel phase at half rate.
        let phase: SIMD2<Float>
        switch location {
        case String(kCVImageBufferChromaLocation_Center): phase = .zero
        case String(kCVImageBufferChromaLocation_TopLeft): phase = SIMD2(0.25, 0.25)
        case String(kCVImageBufferChromaLocation_Top): phase = SIMD2(0, 0.25)
        case String(kCVImageBufferChromaLocation_BottomLeft): phase = SIMD2(0.25, -0.25)
        case String(kCVImageBufferChromaLocation_Bottom): phase = SIMD2(0, -0.25)
        default: phase = SIMD2(0.25, 0) // Left (H.264/HEVC progressive 4:2:0 default).
        }
        return SIMD2(scale.x == 1 ? 0 : phase.x, scale.y == 1 ? 0 : phase.y)
    }

    func rgb(_ sample: SIMD3<Float>) -> SIMD3<Float> {
        simd_clamp(matrix * (sample - offset), SIMD3(repeating: 0), SIMD3(repeating: 1))
    }
}
