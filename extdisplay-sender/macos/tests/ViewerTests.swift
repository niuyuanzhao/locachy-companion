// SPDX-License-Identifier: GPL-3.0-or-later
// Pure tests for a view of another computer: sizes and their pacing, the
// messages, access units, acknowledgements, the way to the glass, numbers,
// sound, keys, scrolling, gamepads and colour. No window, GPU, decoder, sound
// device, controller or connection is opened, and no event is posted.
import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import simd

@main
enum ViewerTests {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        print("\(condition ? "PASS" : "FAIL"): \(name)")
        if !condition { failures += 1 }
    }

    static func throwing(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch { return true }
    }

    static func main() {
        sizeTests()
        screenScaleTests()
        limitTests()
        pacingTests()
        messageTests()
        pointerLockTests()
        accessUnitTests()
        ledgerTests()
        glassTests()
        statsTests()
        soundTests()
        keyTests()
        pointerTests()
        pointerCaptureTests()
        movementTests()
        gamepadTests()
        gamepadQueueTests()
        colourTests()
        if failures == 0 {
            print("PASS: all viewer tests")
            exit(0)
        }
        print("FAIL: \(failures) viewer test(s)")
        exit(1)
    }

    // MARK: - Sizes

    static func sizeTests() {
        let odd = StreamSize(fitting: 1367, 769)
        check(odd.width == 1366 && odd.height == 768, "rounds an odd window down to even sides")
        let small = StreamSize(fitting: 10, 0)
        check(small.width == 64 && small.height == 64, "never asks for less than 64 pixels a side")
        let large = StreamSize(fitting: 9000, 9000)
        check(large.width == 8192 && large.height == 4608 && large.width * large.height <= Wire.maxPixels,
              "keeps a huge window within the side and pixel limits")
        let tall = StreamSize(fitting: 1000, 8192)
        check(tall.width == 1000 && tall.height == 8192, "any aspect ratio is allowed")
        check((try? StreamSize(typed: " 3440", "1440 ")) == StreamSize(fitting: 3440, 1440), "accepts a typed size exactly")
        for (width, height, why) in [("1367", "768", "an odd width"), ("0", "768", "zero"), ("8194", "768", "too wide a size"),
                                     ("8192", "8192", "too many pixels"), ("12a", "768", "text")] {
            check(throwing { _ = try StreamSize(typed: width, height) }, "refuses \(why) instead of changing it")
        }
    }

    static func screenScaleTests() {
        let native = DisplayModeSample.nativeFlag, stretched = DisplayModeSample.stretchedFlag
        // 4K 3840x2160 monitor running macOS "3008x1692" scaled HiDPI (6016x3384 2x backing buffer).
        let modes4k = [
            DisplayModeSample(pointsWidth: 3008, pointsHeight: 1692, pixelWidth: 6016, pixelHeight: 3384, ioFlags: 0),
            DisplayModeSample(pointsWidth: 1920, pointsHeight: 1080, pixelWidth: 3840, pixelHeight: 2160, ioFlags: native),
            DisplayModeSample(pointsWidth: 3840, pointsHeight: 2160, pixelWidth: 3840, pixelHeight: 2160, ioFlags: native),
            DisplayModeSample(pointsWidth: 1600, pointsHeight: 1200, pixelWidth: 3200, pixelHeight: 2400, ioFlags: native | stretched),
        ]
        let s4k = ScreenScale.resolve(framePoints: CGSize(width: 3008, height: 1692), backingScale: 2, modes: modes4k)
        check(s4k.capped && s4k.panelPixels == PixelSize(width: 3840, height: 2160) && abs(s4k.factor - 3840.0 / 3008.0) < 1e-9,
              "caps a 4K panel at 3008x1692 HiDPI to its 3840x2160 physical density (~1.277x) instead of 2x backing")
        let winPx = s4k.pixels(for: CGSize(width: 2048, height: 1332))
        check(StreamSize(fitting: Int(winPx.width), Int(winPx.height)) == StreamSize(fitting: 2614, 1700),
              "a 2048x1332 window on 4K@3008x1692 requests 2614x1700 instead of 4096x2664")
        let fullPx = s4k.pixels(for: CGSize(width: 3008, height: 1692))
        check(StreamSize(fitting: Int(fullPx.width), Int(fullPx.height)) == StreamSize(fitting: 3840, 2160),
              "full screen on 4K@3008x1692 requests exact 3840x2160")
        // On a scaled 4K display, both windowed and full-screen drawables target exact 2x
        // WindowServer backing pixels with 47/30 grid-aligned Metal Lanczos-3 upsampling
        // while the remote machine encodes only physical panel pixels.
        check(s4k.drawablePixels(for: CGSize(width: 3008, height: 1634)) == CGSize(width: 6016, height: 3268)
              && s4k.drawablePixels(for: CGSize(width: 3008, height: 1692)) == CGSize(width: 6016, height: 3384)
              && abs(s4k.drawableUpscale.width - 47.0 / 30.0) < 1e-9
              && abs(s4k.drawableUpscale.height - 47.0 / 30.0) < 1e-9,
              "scaled 4K targets exact 2x WindowServer backing with 47/30 Metal upscale while streaming physical pixels")

        // Global backing origin & physical-grid phase alignment for arbitrary window positions.
        let dellFrame = CGRect(x: -3008, y: 0, width: 3008, height: 1692)
        let winRect = CGRect(x: -2256, y: 718, width: 1512, height: 921)
        let origin = s4k.globalBackingOrigin(contentScreenRect: winRect, screenFrame: dellFrame)
        check(origin == CGPoint(x: 1504, y: 106),
              "globalBackingOrigin computes exact top-down WindowServer backing offset on negative-X external displays")
        let phase = s4k.physicalPhaseOffset(forBackingOrigin: origin)
        check(abs(phase.x) < 1e-9 && abs(phase.y - (106.0 * 30.0 / 47.0 - 68.0)) < 1e-9,
              "physicalPhaseOffset locks stream pixels onto the exact global 3840x2160 physical grid")
        let globalBackingY = 78.5 * 47.0 / 30.0
        let localAtY = globalBackingY - Double(origin.y)
        let sampledFromY = localAtY * (30.0 / 47.0) + Double(phase.y)
        check(abs(sampledFromY - 10.5) < 1e-9,
              "phase-aligned shader coordinates hit exact integer stream pixel centers on physical panel centers")
        check(s4k.physicalPhaseOffset(forBackingOrigin: .zero) == .zero
              && ScreenScale.unscaled(2).physicalPhaseOffset(forBackingOrigin: CGPoint(x: 123, y: 456)) == .zero,
              "full screen at (0,0) and uncapped displays have zero phase offset")

        // Same 4K panel in explicit 1x low-res 1920x1080 never upscales past backingScale = 1.
        let s1x = ScreenScale.resolve(framePoints: CGSize(width: 1920, height: 1080), backingScale: 1, modes: modes4k)
        check(!s1x.capped && s1x.factor == 1, "a 1x mode on a 4K panel stays at 1x")

        // Notched built-in 3024x1964 Retina: default 1512x982 stays exact 2x; More Space 1800x1169 caps to 1.68x.
        let modesNotch = [
            DisplayModeSample(pointsWidth: 1512, pointsHeight: 982, pixelWidth: 3024, pixelHeight: 1964, ioFlags: native),
            DisplayModeSample(pointsWidth: 1512, pointsHeight: 945, pixelWidth: 3024, pixelHeight: 1890, ioFlags: native),
            DisplayModeSample(pointsWidth: 1800, pointsHeight: 1169, pixelWidth: 3600, pixelHeight: 2338, ioFlags: 0),
        ]
        let sBuiltIn = ScreenScale.resolve(framePoints: CGSize(width: 1512, height: 982), backingScale: 2, modes: modesNotch)
        check(!sBuiltIn.capped && sBuiltIn.factor == 2 && sBuiltIn.panelPixels == PixelSize(width: 3024, height: 1964),
              "built-in notched Retina at default resolution stays exact 2x")
        let sSafe = sBuiltIn.pixels(for: CGSize(width: 1512, height: 945))
        check(sSafe == CGSize(width: 3024, height: 1890), "and below-camera full screen asks for 3024x1890")
        let sMore = ScreenScale.resolve(framePoints: CGSize(width: 1800, height: 1169), backingScale: 2, modes: modesNotch)
        check(sMore.capped && abs(sMore.factor - 3024.0 / 1800.0) < 1e-3,
              "built-in Retina in More Space caps to its 3024x1964 physical panel")

        // Rotated 90 degrees: works whether CoreGraphics reports unrotated or pre-rotated mode dimensions.
        let sRotUnrotated = ScreenScale.resolve(framePoints: CGSize(width: 1692, height: 3008), backingScale: 2,
                                                modes: modes4k, rotationDegrees: 90)
        let modes4kRotated = [DisplayModeSample(pointsWidth: 1080, pointsHeight: 1920, pixelWidth: 2160, pixelHeight: 3840, ioFlags: native)]
        let sRotPre = ScreenScale.resolve(framePoints: CGSize(width: 1692, height: 3008), backingScale: 2,
                                          modes: modes4kRotated, rotationDegrees: 270)
        check(sRotUnrotated.capped && sRotUnrotated.panelPixels == PixelSize(width: 2160, height: 3840)
              && abs(sRotUnrotated.factor - 2160.0 / 1692.0) < 1e-9 && sRotPre == sRotUnrotated,
              "rotated 90/270 displays handle both unrotated and pre-rotated mode lists without double-swapping")

        // Missing or ambiguous native flags fall back cleanly to backingScale.
        let noNative = ScreenScale.resolve(framePoints: CGSize(width: 3008, height: 1692), backingScale: 2,
                                           modes: [DisplayModeSample(pointsWidth: 3008, pointsHeight: 1692, pixelWidth: 6016, pixelHeight: 3384, ioFlags: 0)])
        let ambiguous = ScreenScale.resolve(framePoints: CGSize(width: 3008, height: 1692), backingScale: 2, modes: [
            DisplayModeSample(pointsWidth: 1920, pointsHeight: 1080, pixelWidth: 3840, pixelHeight: 2160, ioFlags: native),
            DisplayModeSample(pointsWidth: 1280, pointsHeight: 1440, pixelWidth: 2560, pixelHeight: 2880, ioFlags: native),
        ])
        check(!noNative.capped && noNative.factor == 2 && noNative.panelPixels == nil
              && !ambiguous.capped && ambiguous.factor == 2 && ambiguous.panelPixels == nil,
              "missing or ambiguous native modes fall back safely to backingScale")

        // Round-trip stability: contentPoints(for:) always maps back to the exact even StreamSize without shrink loops.
        var roundTripOK = true
        for scale in [s4k, sMore, sBuiltIn, s1x] {
            for w in stride(from: 640, through: 2620, by: 2) {
                let target = StreamSize(fitting: w, 1000)
                let pts = scale.contentPoints(for: target)
                let back = scale.pixels(for: pts)
                if StreamSize(fitting: Int(back.width), Int(back.height)) != target { roundTripOK = false; break }
            }
        }
        check(roundTripOK, "contentPoints(for:) round-trips every even target size without wobbling or shrinking")

        // Pointer normalization stays exact in capped physical drawable coordinates.
        let drawn = StreamSize(fitting: 2614, 1700).shown(in: s4k.pixels(for: CGSize(width: 2048, height: 1332)), limit: nil)
        let shownPts = s4k.points(for: drawn)
        let midPt = s4k.pixelPoint(for: CGPoint(x: shownPts.width / 2, y: shownPts.height / 4))
        let norm = WirePointer.normalized(midPt, in: drawn, clamped: false)
        check(norm != nil && abs(norm!.x - 0.5) < 1e-9 && abs(norm!.y - 0.25) < 1e-9,
              "pointer coordinates map accurately across capped physical scale")
    }

    // What the other computer's GPU encodes at most, and what becomes of a window and a full screen with more pixels.
    static func limitTests() {
        let limit = StreamLimit(width: 4096, height: 2304)
        check(request(4096, 2304).within(limit) == request(4096, 2304) && request(1000, 2304).within(limit) == request(1000, 2304)
              && request(8000, 4000).within(nil) == request(8000, 4000), "a size up to the limit is asked for as it is")
        let full = request(6016, 3384).within(limit)
        check(full.size == StreamSize(fitting: 4096, 2304) && abs(full.scale - 2 * 4096 / 6016.0) < 1e-9 && full.rate == 120,
              "a larger screen asks for the limit in its proportions, with the scale that keeps the size of things")
        let tall = request(2000, 4000).within(limit)
        check(tall.size == StreamSize(fitting: 1152, 2304) && abs(tall.scale - 1.152) < 1e-9, "the side that is too long decides")
        check(full.within(limit) == full, "a request within the limit stays the same")
        check(request(8192, 4608).within(StreamLimit(width: 64, height: 64)).scale == Wire.scales.lowerBound, "the scale stays in the range of hello")

        let screen = CGSize(width: 6016, height: 3384), most = StreamSize(fitting: 4096, 2304)
        check(most.shown(in: screen, limit: limit) == screen, "the largest picture fills a larger screen of its proportions")
        check(StreamSize(fitting: 4096, 2222).shown(in: CGSize(width: 6016, height: 3266), limit: limit) == CGSize(width: 6016, height: 3266),
              "without a line that even sides leave open")
        check(StreamSize(fitting: 2048, 1536).shown(in: screen, limit: limit) == CGSize(width: 4512, height: 3384),
              "other proportions keep theirs, with black beside them")
        check(most.shown(in: screen, limit: nil) == CGSize(width: 4096, height: 2304)
              && StreamSize(fitting: 1280, 800).shown(in: CGSize(width: 3024, height: 1890), limit: limit) == CGSize(width: 1280, height: 800)
              && StreamSize(fitting: 1920, 1080).shown(in: CGSize(width: 1280, height: 720), limit: limit) == CGSize(width: 1920, height: 1080),
              "anywhere else one pixel is one pixel")
        check(WirePointer.normalized(CGPoint(x: 3008, y: 846), in: most.shown(in: screen, limit: limit), clamped: false) == CGPoint(x: 0.5, y: 0.25),
              "and the pointer is where the enlarged picture shows it")

        check((try? StreamSize(typed: "4096", "2304", within: limit, of: "Den")) == most, "a typed size may reach the limit")
        do {
            _ = try StreamSize(typed: "4098", "2304", within: limit, of: "Den")
            check(false, "and not pass it")
        } catch { check(String(describing: error).contains("Den's GPU encodes, which is 4096 x 2304 at most"), "a larger one is refused with whose limit it is") }
        check(most.words(limit) == "4096 x 2304, the most its GPU encodes" && StreamSize(fitting: 1000, 2304).words(limit).hasSuffix("encodes")
              && StreamSize(fitting: 4094, 2302).words(limit) == "4094 x 2302" && most.words(nil) == "4096 x 2304",
              "the menu says why a picture is no larger, and only then")

        // hello came before the limit was known; the other computer has reduced it by the same rule.
        var pacer = RequestPacer()
        func welcome(after hello: DisplayRequest) {
            pacer = RequestPacer()
            pacer.hello(hello)
            pacer.negotiated = true
            pacer.keep(within: limit)
        }
        welcome(after: request(6016, 3384))
        check(pacer.want(full) == nil && pacer.answered(most) == nil && pacer.satisfied(full) && pacer.want(full) == nil,
              "a full screen that asked for too much asks nothing more")
        welcome(after: request(6016, 3268))
        let window = request(4096, 2224) // Brought down to the limit, at the scale of its screen.
        check(pacer.want(window) == nil && pacer.answered(window.size) == window && pacer.answered(window.size) == nil && pacer.want(window) == nil,
              "a window that was too large asks once more, for its new size")
        welcome(after: request(1280))
        check(pacer.want(request(1280)) == nil && pacer.answered(request(1280).size) == nil && pacer.satisfied(request(1280)),
              "one that was not asks nothing more")
    }

    static func request(_ width: Int, _ height: Int = 800, scale: Double = 2, rate: Int = 120) -> DisplayRequest {
        DisplayRequest(size: StreamSize(fitting: width, height), scale: scale, rate: rate)
    }

    static func pacingTests() {
        var pacer = RequestPacer()
        check(pacer.want(request(1000)) == nil, "nothing is asked for before hello")
        pacer.hello(request(1000))
        check(pacer.want(request(1200)) == nil && pacer.want(request(1400)) == nil && pacer.waiting == request(1400),
              "while hello is unanswered only the newest size waits")
        pacer.negotiated = true
        check(pacer.answered(request(1000).size) == request(1400), "the first streamConfig lets the newest size go")
        check(pacer.want(request(1500)) == nil && pacer.want(request(1600)) == nil, "one request at a time")
        check(pacer.answered(request(1400).size) == request(1600) && pacer.waiting == nil, "the sizes in between are never sent")
        check(pacer.answered(request(1600).size) == nil && !pacer.unanswered, "nothing more to ask once the window rests")
        check(pacer.want(request(1600)) == nil && pacer.satisfied(request(1600)), "the same size is not asked for twice")
        check(pacer.want(request(1600, scale: 1)) == request(1600, scale: 1), "another scale at the same size is a new request")
        _ = pacer.answered(request(1600).size)
        check(pacer.want(request(1600, scale: 1, rate: 60)) == request(1600, scale: 1, rate: 60), "another refresh rate too")
        _ = pacer.answered(request(1600).size)

        // Dragged away and back before the answer: what was asked for is what is wanted.
        _ = pacer.want(request(2000))
        _ = pacer.want(request(2200))
        _ = pacer.want(request(2000))
        check(pacer.answered(request(2000).size) == nil && pacer.waiting == nil, "a size that came back to the asked one is not sent again")

        // The sender's limit: the window takes the granted size, which asks nothing new.
        _ = pacer.want(request(8000, 4000))
        check(pacer.answered(StreamSize(fitting: 4096, 2048)) == nil && pacer.want(request(4096, 2048)) == nil,
              "a smaller size than asked, from one that names no limit, is taken without asking again")

        var old = RequestPacer()
        old.hello(request(1000))
        _ = old.want(request(1200))
        check(old.answered(request(1000).size) == nil && old.want(request(1300)) == nil && !old.satisfied(request(1300)),
              "without displayConfig in welcome no size is ever asked for")
        let bounds = DisplayRequest(size: request(1000).size, scale: 5, rate: 0)
        check(bounds.scale == 4 && bounds.rate == 1 && request(1000, rate: 360).rate == 240, "scale and rate stay in the range of hello")
    }

    // MARK: - Messages

    static func messageTests() {
        let hello = ViewerProfile.hello(request(3024, 1890), videoCaps: ["hevc444", "h264"], host: "Test Mac")
        do {
            let decoded = try Wire.object(Wire.json(hello))
            check(decoded["type"] as? String == "hello" && decoded["pv"] as? Int == 3 && decoded["locachy"] as? Int == 1
                  && decoded["extendedOnly"] as? Bool == true && decoded["frameAck"] as? Bool == true
                  && decoded["displayConfig"] as? Bool == true && decoded["pixelsWide"] as? Int == 3024
                  && decoded["pixelsHigh"] as? Int == 1890 && decoded["scale"] as? Double == 2
                  && decoded["displayMaxFrameRate"] as? Int == 120, "hello carries the window's pixels, scale and refresh rate")
            let caps = decoded["videoCaps"] as? [[String: Any]] ?? []
            check(caps.compactMap { $0["codec"] as? String } == ["hevc444", "h264"] && caps.allSatisfy { $0["maxFrameRate"] as? Int == 120 },
                  "hello offers exactly the codecs this Mac decodes")
            check(Set(decoded["input"] as? [String] ?? []) == Set(Wire.capabilities + ["capsLock", "screenState", "motion", "gamepad", "pointerLock"]),
                  "hello offers every input name of a view")
            check(decoded["audio"] as? [String] == ["pcm-s16le-48000-2"], "hello asks for the sound in the one format it plays")
            check(try Panel(hello: decoded).frameAck, "the hello is one a display would send")
        } catch { check(false, "hello: \(error)") }

        let config = request(1280, 720, scale: 1, rate: 60).message
        check(config.count == 5 && config["type"] as? String == "displayConfig" && config["pixelsWide"] as? Int == 1280
              && config["pixelsHigh"] as? Int == 720 && config["scale"] as? Double == 1
              && config["displayMaxFrameRate"] as? Int == 60, "displayConfig has the documented fields and no other")

        do {
            let profile = try ViewerProfile(welcome: ["type": "welcome", "locachy": 1, "extended": true, "displayConfig": true,
                                                      "input": Wire.capabilities + ["motion", "gamepad", "pointerLock"]])
            check(profile.displayConfig && profile.input.contains("motion") && !profile.input.contains("capsLock"),
                  "welcome tells what both ends have")
            let older = try ViewerProfile(welcome: ["type": "welcome", "locachy": 1, "extended": true, "input": Wire.capabilities])
            check(profile.input.contains("gamepad") && !older.input.contains("gamepad"), "gamepad is only negotiated in welcome")
            check(profile.input.contains("pointerLock") && !older.input.contains("pointerLock"), "welcome can agree to pointer lock")
            let motionOnly = try ViewerProfile(welcome: ["type": "welcome", "locachy": 1, "extended": true,
                                                         "input": Wire.capabilities + ["motion"]])
            let lockOnly = try ViewerProfile(welcome: ["type": "welcome", "locachy": 1, "extended": true,
                                                       "input": Wire.capabilities + ["pointerLock"]])
            check(motionOnly.input.contains("motion") && !motionOnly.input.contains("pointerLock")
                  && lockOnly.input.contains("pointerLock") && !lockOnly.input.contains("motion"),
                  "welcome does not infer either pointer capability from the other")
            check(!older.displayConfig, "displayConfig is off without its field")
            let heard = try ViewerProfile(welcome: ["type": "welcome", "locachy": 1, "extended": true, "input": Wire.capabilities,
                                                    "audio": "pcm-s16le-48000-2"])
            check(heard.sound && !older.sound, "and there is sound only if the other computer says so")
            func welcome(_ sides: [String: Any]) throws -> ViewerProfile {
                try ViewerProfile(welcome: sides.merging(["type": "welcome", "locachy": 1, "extended": true, "input": Wire.capabilities]) { $1 })
            }
            check(try welcome(["maxEncodeWide": 4096, "maxEncodeHigh": 2304]).limit == StreamLimit(width: 4096, height: 2304) && older.limit == nil,
                  "welcome names the largest picture its GPU encodes; an older one does not")
            for sides in [["maxEncodeWide": 4096], ["maxEncodeWide": 4096, "maxEncodeHigh": 0], ["maxEncodeWide": "4096", "maxEncodeHigh": 2304],
                          ["maxEncodeWide": 8194, "maxEncodeHigh": 2304]] as [[String: Any]] {
                check(throwing { _ = try welcome(sides) }, "refuses the limit \(sides.sorted { $0.key < $1.key }.map { "\($0.value)" })")
            }
        } catch { check(false, "welcome: \(error)") }
        check(throwing { _ = try ViewerProfile(welcome: ["type": "welcome", "locachy": 1, "extended": true, "input": ["key"]]) },
              "refuses a welcome without the required input")

        let gaming = ViewUnavailable(rawValue: "gaming")?.words("Den")
        check([ViewState.connecting, .held(""), .held("Desk B"), .waiting, .ended("")].allSatisfy { !$0.works }
              && ViewState.showing.works && ViewState.locked.works,
              "only a picture or a locked screen clears the backoff and the reason, held does not")
        check(ViewState.held("Desk B").isElsewhere && !ViewState.held("").isElsewhere && !ViewState.waiting.isElsewhere,
              "a window goes only when another computer is named that sees the screen")
        check(ViewState(heldFor: "This Mac", thisMac: "This Mac") == .held("") && ViewState(heldFor: "Desk B", thisMac: "This Mac") == .held("Desk B"),
              "a receiver that has not noticed the broken link yet names this Mac, which is not another computer")
        check([ViewState.connecting, .held(""), .waiting].allSatisfy { $0.words(reason: gaming) == gaming }
              && ViewState.showing.words(reason: gaming) != gaming && ViewState.held("Desk B").words(reason: gaming) == "showing its screen on Desk B",
              "the menu goes on giving the reason through the next tries")
        check(ViewState.held("").words(reason: nil) == "waiting to be chosen there"
              && ViewState.connecting.words(reason: nil) == "connecting to its screen…",
              "held without a name says that this Mac waits to be chosen, not that another computer has the screen")
        check(ViewUnavailable(rawValue: "gaming")?.words("Den") == "Den is running a gaming session on its own screens."
              && ViewUnavailable(rawValue: "stopped")?.words("Den") == "Den's desktop ended or could not start."
              && ViewUnavailable(rawValue: "later") == nil, "says why there is no desktop, for the reasons it knows")

        let stream: [String: Any] = ["type": "streamConfig", "codec": "hevc", "width": 1920, "height": 1200, "framesPerSecond": 120]
        do {
            let parsed = try StreamConfig(stream)
            check(parsed.codec == .hevc && parsed.size == StreamSize(fitting: 1920, 1200) && parsed.rate == 120, "reads streamConfig")
        } catch { check(false, "streamConfig: \(error)") }
        for (field, value) in [("codec", "av1"), ("width", 1921), ("height", 0), ("framesPerSecond", 241)] as [(String, Any)] {
            check(throwing { _ = try StreamConfig(stream.merging([field: value]) { $1 }) }, "refuses streamConfig with \(field) \(value)")
        }
    }

    static func pointerLockTests() {
        func parse(_ json: String) throws -> PointerLock? {
            try PointerLock(Wire.object(Data(json.utf8)))
        }
        do {
            check(try parse(#"{"type":"pointerLock","locked":true}"#)?.locked == true, "pointerLock reads a lock")
            check(try parse(#"{"type":"pointerLock","locked":false}"#)?.locked == false, "pointerLock reads an unlock")
            check(try parse(#"{"type":"screenState","locked":0,"extra":true}"#) == nil, "pointerLock ignores other message types")
        } catch { check(false, "pointerLock: \(error)") }
        for json in [
            #"{"type":"pointerLock"}"#,
            #"{"type":"pointerLock","on":true}"#,
            #"{"type":"pointerLock","locked":true,"extra":0}"#,
            #"{"type":"pointerLock","locked":0}"#,
            #"{"type":"pointerLock","locked":1}"#,
            #"{"type":"pointerLock","locked":"true"}"#,
            #"{"type":"pointerLock","locked":null}"#
        ] {
            check(throwing { _ = try parse(json) }, "pointerLock refuses \(json)")
        }
    }

    // MARK: - Access units

    static func annexB(_ units: [[UInt8]], start: [UInt8] = AnnexB.start) -> Data {
        units.reduce(into: Data()) { $0.append(contentsOf: start + $1) }
    }

    static func accessUnitTests() {
        let sps: [UInt8] = [0x67, 0x64, 0, 0x33], pps: [UInt8] = [0x68, 0xee, 0x3c], idr: [UInt8] = [0x65, 0x88, 0, 0, 3, 1, 0x80]
        let key = AccessUnit(annexB([[0x09, 0x10], sps, pps, idr]), codec: .h264)
        check(key?.parameterSets == [Data(sps), Data(pps)] && key?.keyframe == true, "takes H.264 parameter sets out of a keyframe")
        check(key?.sample == Data([0, 0, 0, 7] + idr), "gives every other unit its four-byte length and drops the delimiter")
        let delta = AccessUnit(annexB([[0x41, 0x9a, 1], [0x41, 0x9b, 2, 3]]), codec: .h264)
        check(delta?.keyframe == false && delta?.parameterSets.isEmpty == true
              && delta?.sample == Data([0, 0, 0, 3, 0x41, 0x9a, 1, 0, 0, 0, 4, 0x41, 0x9b, 2, 3]), "keeps every slice of a picture")

        let vps: [UInt8] = [0x40, 1, 0x0c], hsps: [UInt8] = [0x42, 1, 1], hpps: [UInt8] = [0x44, 1, 0xc1], cra: [UInt8] = [0x2a, 1, 0xaf]
        let hevc = AccessUnit(annexB([vps, hsps, hpps, cra]), codec: .hevc)
        check(hevc?.parameterSets == [Data(vps), Data(hsps), Data(hpps)] && hevc?.keyframe == true && hevc?.sample == Data([0, 0, 0, 3] + cra),
              "reads HEVC parameter sets and a random access picture")
        check(AccessUnit(annexB([[0x02, 1, 0xd0]]), codec: .hevc)?.keyframe == false, "an HEVC trailing picture is no keyframe")

        check(AccessUnit(annexB([sps, pps, idr], start: [0, 0, 1]), codec: .h264) == AccessUnit(annexB([sps, pps, idr]), codec: .h264),
              "three-byte start codes give the same units")
        check(AccessUnit(Data(#"{"cap":1,"snd":2}"#.utf8) + annexB([idr]), codec: .h264)?.keyframe == true,
              "skips a telemetry prefix before the first start code")
        // A slice of a bigger buffer has indices that do not start at 0.
        let slice = (Data([9, 9, 9]) + annexB([sps, idr])).dropFirst(3)
        check(AccessUnit(slice, codec: .h264)?.parameterSets == [Data(sps)], "reads a payload that is a slice")
        for (payload, why) in [(Data(), "nothing"), (Data([1, 2, 3, 4, 5]), "no start code"), (Data(AnnexB.start), "an empty unit"),
                               (Data([7]) + annexB([idr]), "bytes before the start code that are no prefix"),
                               (annexB([sps, pps]), "parameter sets without a picture")] {
            check(AccessUnit(payload, codec: .h264) == nil, "refuses \(why)")
        }
        check(AccessUnit.isSound(Data("LAU1".utf8) + Data(count: 8)) && !AccessUnit.isSound(annexB([idr])), "tells sound from pictures")
    }

    // MARK: - Acknowledgements

    static func ledgerTests() {
        var ledger = FrameLedger()
        let first = ledger.receive(), second = ledger.receive()
        check(ledger.drop(second) == 0, "a picture dropped early waits for the one before it")
        check(ledger.present(first) == 2, "and is acknowledged together with it")
        check(ledger.present(first) == 0 && ledger.drop(second) == 0, "a message is never acknowledged twice")
        let third = ledger.receive(), fourth = ledger.receive()
        check(ledger.present(fourth) == 2 && ledger.present(third) == 0, "a presented picture settles the one it replaced")
        check(ledger.drop(ledger.receive()) == 1, "a picture that did not decode is acknowledged at once")
        check(ledger.resume() == 0, "a window that was not hidden releases nothing")
        // Hidden: one picture was on its way to the screen, one more comes in and is dropped.
        let shown = ledger.receive()
        ledger.pause()
        let last = ledger.receive()
        check(ledger.present(shown) == 0 && ledger.drop(last) == 0 && ledger.received - ledger.acknowledged == 2,
              "a hidden window holds the acknowledgements back, which stops the sender")
        check(ledger.resume() == 2 && ledger.resume() == 0, "and gives them all once it is seen again")
        ledger.pause()
        let lost = ledger.receive()
        check(ledger.resume() == 1 && ledger.present(lost) == 0, "also for a picture nothing was reported about")
        check(ledger.present(last) == 0 && ledger.present(lost + 1) == 0 && ledger.acknowledged == ledger.received,
              "late and unknown reports change nothing")

        // The most a sender has under way, all of it hidden.
        var eight = FrameLedger()
        let under = (0..<8).map { _ in eight.receive() }
        eight.pause()
        check(under.allSatisfy { ($0 == 8 ? eight.present($0) : eight.drop($0)) == 0 } && eight.resume() == 8,
              "eight pictures under way are held back and then acknowledged together")

        // Whatever happens to each picture, the count and the window hold.
        var random = SystemRandomNumberGenerator()
        var run = FrameLedger(), sent = 0, held = true
        for _ in 0..<2000 {
            let one = run.receive(), two = run.receive()
            for id in Bool.random(using: &random) ? [one, two] : [two, one] {
                if Int.random(in: 0..<8, using: &random) == 0 { run.pause() }
                sent += Bool.random(using: &random) ? run.drop(id) : run.present(id)
            }
            sent += run.resume()
            held = held && sent == run.received
        }
        check(held, "exactly one acknowledgement for every message in every order")
    }

    // MARK: - The way to the glass

    // A screen of 60 Hz. What is drawn comes on it in order, one at each
    // refresh, the first at least `way` after the drawing. How long each took
    // from its arrival to the glass; nil for one that was left out.
    static func glass(_ arrivals: [Double], way: (Int) -> Double) -> [Double?] {
        let refresh = 1.0 / 60
        var queue = GlassQueue(), took = [Double?](repeating: nil, count: arrivals.count)
        var underWay: [(shown: Double, drawn: Double, behind: Bool)] = [], lastRefresh = 0
        var held: (picture: Int, until: Double)?
        func settle(_ now: Double) {
            while let first = underWay.first, first.shown <= now {
                underWay.removeFirst()
                queue.reached(after: first.shown - first.drawn, behind: first.behind, refresh: refresh)
            }
        }
        func draw(_ picture: Int, at now: Double) {
            settle(now)
            lastRefresh = max(lastRefresh + 1, Int(((now + way(picture)) / refresh).rounded(.up)))
            let shown = Double(lastRefresh) * refresh
            underWay.append((shown, now, !underWay.isEmpty))
            took[picture] = shown - arrivals[picture]
        }
        for (picture, now) in arrivals.enumerated() {
            if let waiting = held, waiting.until <= now { draw(waiting.picture, at: waiting.until) }
            held = nil // Drawn, or replaced by this one.
            settle(now)
            if queue.leavesOut(behind: !underWay.isEmpty) {
                held = (picture, now + 1.25 * refresh)
            } else {
                draw(picture, at: now)
            }
        }
        if let held { draw(held.picture, at: held.until) }
        return took
    }

    static func glassTests() {
        let refresh = 1.0 / 60, usual = refresh - 0.005 // Pictures come 5 ms after a refresh.
        func near(_ took: Double?, _ expected: Double) -> Bool { took.map { abs($0 - expected) < 1e-6 } ?? false }
        let steady = (0..<120).map { Double($0) * refresh + 0.005 }
        check(glass(steady) { _ in 0.004 }.allSatisfy { near($0, usual) }, "a steady stream is never held up or thinned out")

        // One picture comes 15 ms late, right before the next one.
        var hiccup = steady
        hiccup[30] += 0.015
        let after = glass(hiccup) { _ in 0.004 }
        check(near(after[31], usual + refresh), "two pictures at once: the second waits a refresh longer")
        check(after.filter { $0 == nil }.count == 1 && after.suffix(80).allSatisfy { near($0, usual) },
              "and one picture is left out, so that the wait does not stay")

        let window = glass(steady) { $0 < 60 ? 0.004 : 0.004 + refresh }
        check(!window.contains { $0 == nil } && window.suffix(50).allSatisfy { near($0, usual + refresh) },
              "a longer way, as in a window, is not taken for a queue")

        let fast = glass((0..<606).map { Double($0) / 60.6 + 0.001 }) { _ in 0.004 }
        check((4...10).contains(fast.filter { $0 == nil }.count) && fast.allSatisfy { ($0 ?? 0) < 0.034 },
              "a stream a little faster than the screen loses its surplus and never waits a whole refresh more")

        check(near(glass(Array(hiccup.prefix(36))) { _ in 0.004 }.last!, usual + refresh), "a picture that gave way is shown in time when none follows")
        check(near(glass(hiccup.prefix(35) + [3.005]) { _ in 0.004 }.last!, usual), "the first one after a pause is shown at once")
    }

    // MARK: - Numbers

    static func statsTests() {
        var stats = ViewStats()
        check(stats.finish() == nil, "a view without pictures has no numbers")
        var early = 0
        for id in 0..<600 {
            let now = 100 + Double(id) / 60
            if stats.receive(id, at: now) != nil { early += 1 }
            stats.decoded(in: 0.005)
            if id == 300 { stats.drop(id) } else { stats.show(id, at: now + (id == 10 ? 0.05 : 0.02)) }
            stats.show(id, at: now + 5) // Drawn again.
        }
        let ten = stats.receive(600, at: 110)
        check(early == 0 && ten?.received == 600 && ten?.shown == 599 && ten?.dropped == 1, "counts every picture once, in ten seconds")
        check(ten?.words == "59.9 pictures a second in 10.0 s (600 received, 1 dropped), received to shown 20.0 ms (worst 50.0), decoding 5.0 ms",
              "says how fast and how late they were in one line")
        stats.show(600, at: 110.02)
        let one = stats.receive(601, at: 500)
        check(one?.received == 1 && one?.shown == 1 && (one?.seconds ?? 1) < 0.1, "a pause is part of no period")
        stats.hidden()
        stats.show(601, at: 9000)
        let last = stats.finish()
        check(last?.received == 1 && last?.shown == 0 && last?.dropped == 1 && last?.words == "0.0 pictures a second in 0.0 s (1 received, 1 dropped)",
              "a picture of a hidden window has no delay")
        check(stats.finish() == nil, "the end is reported once")
    }

    // MARK: - Sound

    static func tone(_ at: Int) -> Float { 0.5 * sinf(2 * .pi * 440 * Float(at % 4800) / 48000) }
    // The tone repeats after 20 messages.
    static let blocks: [Data] = (0..<20).map { block in
        (240 * block..<240 * (block + 1)).reduce(into: Data()) { data, at in
            for _ in 0..<2 { withUnsafeBytes(of: Int16(tone(at) * 32767).littleEndian) { data.append(contentsOf: $0) } }
        }
    }
    static func sound(_ position: UInt32, _ samples: Data) -> Data {
        withUnsafeBytes(of: position.bigEndian) { Data("LAU1".utf8) + Data($0) + samples }
    }

    // A player that takes 512 frames at a time, by its own clock, and the
    // other computer's messages of 240, by another one.
    struct Ear {
        var buffer = SoundBuffer()
        var first: UInt32 = 0
        let clock: Double
        var now = 0.0, origin = 0.0, sent = 0, owed = 0.0
        var previous: Float = 0, step: Float = 0, loudness = 0.0, rate = 1.0

        init(clock: Double = 1, first: UInt32 = 0) { (self.clock, self.first) = (clock, first) }

        // `stalled`: nothing arrives meanwhile, and then all of it at once.
        mutating func listen(_ seconds: Double, stalled: Bool = false) {
            var left = [Float](repeating: 0, count: 1024), right = left
            for _ in 0..<Int(seconds * 48000 / 512) {
                now += 512.0 / 48000
                while !stalled, origin + Double(sent + 1) * 240 / (48000 * clock) <= now {
                    buffer.write(SoundMessage(sound(first &+ UInt32(240 * sent), blocks[sent % 20]))!)
                    sent += 1
                }
                owed += 512 * rate
                let count = Int(owed)
                owed -= Double(count)
                rate = left.withUnsafeMutableBufferPointer { left in
                    right.withUnsafeMutableBufferPointer { right in
                        buffer.read(count, left.baseAddress!, right.baseAddress!)
                    }
                }
                for frame in 0..<count {
                    step = max(step, abs(left[frame] - previous))
                    previous = left[frame]
                    loudness += Double(abs(previous))
                }
            }
        }
        // The tone itself moves by 0.029 from one sample to the next, a fade adds less than 0.005.
        var isSmooth: Bool { step < 0.035 }
        var isOnTime: Bool { abs(Double(buffer.level) - buffer.spare) < 300 }
    }

    static func soundTests() {
        let message = SoundMessage(sound(0x0102_0304, blocks[0]))
        check(message?.position == 0x0102_0304 && message?.samples == blocks[0], "reads a sound message")
        for (payload, why) in [(sound(1, Data()), "no samples"), (sound(1, Data(count: 6)), "half a frame"),
                               (annexB([[0x65, 0x88, 0x80]]), "a picture"), (Data("LAU1".utf8), "no position")] {
            check(SoundMessage(payload) == nil, "refuses sound with \(why)")
        }

        var plain = SoundBuffer(), left = [Float](repeating: 1, count: 512), right = left
        check(plain.read(512, &left, &right) == 1 && left.allSatisfy { $0 == 0 }, "nothing has come yet: silence")
        for block in 0..<10 { plain.write(SoundMessage(sound(UInt32(240 * block), blocks[block]))!) }
        _ = plain.read(512, &left, &right)
        // Of 2400 frames, 512 for this read and 480 to spare: the older ones are left out.
        check(left[0] == 0 && abs(left[300] - tone(1408 + 300)) < 0.0001 && left[300] == right[300] && plain.level == 480,
              "starts with a fade, about 20 ms behind the newest sound")

        var ear = Ear(clock: 1.0001)
        ear.listen(60)
        check(ear.isSmooth && ear.isOnTime && ear.buffer.underruns == 0 && abs(ear.rate - 1.0001) < 0.0002,
              "follows a clock that is a ten-thousandth faster")
        check(ear.buffer.spare == 480, "and keeps the buffer small")

        ear.listen(0.065, stalled: true)
        ear.listen(1)
        let grown = ear.buffer.spare
        check(ear.buffer.underruns == 1 && grown > 1400 && grown <= 1440, "sound that comes too late makes the buffer larger, once")
        check(ear.isSmooth && ear.isOnTime, "it fades out and in again, and what came late is left out")
        ear.listen(20)
        check(ear.buffer.spare < grown - 80 && ear.buffer.spare > 480 && ear.isOnTime, "the buffer shrinks slowly again")

        ear.listen(0.4, stalled: true) // Nothing plays there; its positions run on.
        ear.origin += 0.4
        ear.first &+= 19200
        ear.listen(1)
        check(ear.buffer.underruns == 1 && ear.isSmooth && ear.isOnTime, "a pause of the other computer is no late sound")

        ear.origin -= 0.1 // 100 ms come at once.
        ear.listen(0.5)
        check(ear.buffer.underruns == 1 && ear.isSmooth && ear.isOnTime, "far too much sound is skipped, without a click")

        ear.sent += 10 // 50 ms are missing.
        ear.origin -= 0.05
        ear.listen(0.5)
        check(ear.isSmooth, "the ends beside a missing part are joined without a click")
        check(ear.buffer.takeUnderruns() >= 1 && ear.buffer.underruns == 0, "underruns are counted for one period at a time")

        var plainEar = Ear(), wrapping = Ear(first: .max - 1000)
        plainEar.listen(1)
        wrapping.listen(1)
        check(plainEar.loudness > 0 && plainEar.loudness == wrapping.loudness, "the position may wrap")

        ear.buffer.clear()
        check(ear.buffer.level == 0, "a muted view keeps no sound for later")
    }

    // MARK: - Keyboard

    static let usCodes: [CGKeyCode] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24, 12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30,
                                       0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39, 42, 6, 7, 8, 9, 11, 45, 46, 43, 47, 44, 50, 49]
    static let usPlain = Array("1234567890-=qwertyuiop[]asdfghjkl;'\\zxcvbnm,./` ")
    static let usShifted = Array("!@#$%^&*()_+QWERTYUIOP{}ASDFGHJKL:\"|ZXCVBNM<>?~ ")
    static let us = KeyText { code, shift, option in
        if code == 123 { return "\u{1c}" } // Left arrow: a control character.
        guard !option, let index = usCodes.firstIndex(of: code) else { return nil }
        return String((shift ? usShifted : usPlain)[index])
    }
    // Like a German layout: @ is there only with Option.
    static let german = KeyText { code, shift, option in
        if option { return code == 37 ? "@" : nil }
        guard let index = usCodes.firstIndex(of: code) else { return nil }
        let text = String((shift ? usShifted : usPlain)[index])
        return text == "@" ? "\"" : text
    }

    static func flags(_ semantic: CGEventFlags, _ device: UInt64 = 0) -> CGEventFlags { semantic.union(CGEventFlags(rawValue: device)) }

    static func matches(_ messages: [[String: Any]], code: Int, keysym: Int, modifiers: Int, state: Int, locks: Int = 0) -> Bool {
        guard messages.count == 1, let message = messages.first else { return false }
        return message["type"] as? String == "key" && message["code"] as? Int == code && message["keysym"] as? Int == keysym
            && message["modifiers"] as? Int == modifiers && message["state"] as? Int == state && message["locks"] as? Int == locks
            && message["mapping"] as? String == "logical" && (message["device"] as? Int ?? 0) >= 1
    }

    static func keyTests() {
        check((0...127).allSatisfy { mac in
            guard let code = WireKeys.code(CGKeyCode(mac), iso: false) else { return true }
            return KeyMap.macKeyCode(forEvdev: code) == CGKeyCode(mac)
        }, "every key goes back to itself through the table of the other direction")
        check(WireKeys.code(0, iso: false) == 30 && WireKeys.code(50, iso: false) == 41 && WireKeys.code(36, iso: false) == 28
              && WireKeys.code(126, iso: false) == 103, "maps letters, Grave, Return and arrows")
        check(WireKeys.code(10, iso: true) == 41 && WireKeys.code(50, iso: true) == 86, "undoes the swapped keys of an ISO keyboard")
        check(WireKeys.code(104, iso: false) == 122 && WireKeys.code(102, iso: false) == 123, "sends Kana and Eisu as an Apple keyboard does")
        check(WireKeys.code(63, iso: false) == nil, "keeps Fn on the Mac")
        check(!us.rightOptionIsAltGr && german.rightOptionIsAltGr, "finds out whether the layout needs AltGr")

        var keys = WireKeys()
        keys.capsLockNegotiated = true
        check(matches(keys.key(0, down: true, flags: [], iso: false, text: us), code: 30, keysym: 0x61, modifiers: 0, state: 1), "types a")
        check(keys.key(0, down: true, flags: [], iso: false, text: us).isEmpty, "a repeated press is not sent")
        check(matches(keys.key(0, down: false, flags: .maskShift, iso: false, text: us), code: 30, keysym: 0x61, modifiers: 1, state: 0),
              "a release keeps the keysym of its press")
        check(keys.key(0, down: false, flags: [], iso: false, text: us).isEmpty, "a release without a press is not sent")
        check(matches(keys.key(0, down: true, flags: .maskShift, iso: false, text: us), code: 30, keysym: 0x41, modifiers: 1, state: 1),
              "Shift gives the shifted keysym")
        check(matches(keys.key(8, down: true, flags: .maskControl, iso: false, text: us), code: 46, keysym: 0x63, modifiers: 2, state: 1),
              "Control leaves the letter as it is")
        check(matches(keys.key(123, down: true, flags: [], iso: false, text: us), code: 105, keysym: 0, modifiers: 0, state: 1),
              "a key without a character goes by its position")

        let command = flags(.maskCommand, 0x8)
        check(matches(keys.modifier(55, flags: command, text: us), code: 125, keysym: 0, modifiers: 8, state: 1),
              "Command is the Super key, with the modifiers after the press")
        check(keys.modifier(55, flags: command, text: us).isEmpty, "a modifier is pressed once")
        check(matches(keys.modifier(55, flags: [], text: us), code: 125, keysym: 0, modifiers: 0, state: 0), "and released")
        _ = keys.modifier(56, flags: flags(.maskShift, 0x2), text: us)
        _ = keys.modifier(60, flags: flags(.maskShift, 0x6), text: us)
        check(matches(keys.modifier(56, flags: flags(.maskShift, 0x4), text: us), code: 42, keysym: 0, modifiers: 1, state: 0),
              "releasing one Shift leaves the other one held")

        check(matches(keys.modifier(61, flags: flags(.maskAlternate, 0x40), text: us), code: 100, keysym: 0, modifiers: 4, state: 1),
              "the right Option is Alt where the layout needs no AltGr")
        check(WireKeys.modifiers(flags(.maskAlternate, 0x40), altGr: true) == 16 && WireKeys.modifiers(flags(.maskAlternate, 0x20), altGr: true) == 4
              && WireKeys.modifiers(flags(.maskAlternate, 0x60), altGr: true) == 20, "and AltGr, apart from the left one, where it does")
        check(matches(keys.key(37, down: true, flags: flags(.maskAlternate, 0x40), iso: false, text: german), code: 38, keysym: 0x40,
                      modifiers: 16, state: 1), "types a character of the third level")
        check(!keys.isEmpty, "knows what is held")
        keys.releaseAll()
        check(keys.isEmpty && keys.key(37, down: false, flags: [], iso: false, text: german).isEmpty, "after a cancel no release follows")

        // Caps Lock: the other end's when negotiated, else a key with its lock bits.
        let toggle = keys.capsLock(flags: .maskAlphaShift, text: us)
        check(toggle.count == 1 && toggle[0].count == 1 && toggle[0]["type"] as? String == "capsLockToggle", "Caps Lock is one toggle when negotiated")
        check(matches(keys.key(0, down: true, flags: .maskAlphaShift, iso: false, text: us), code: 30, keysym: 0x61, modifiers: 0, state: 1),
              "and this Mac's own Caps Lock changes no key")
        var plain = WireKeys()
        let press = plain.capsLock(flags: .maskAlphaShift, text: us)
        check(press.count == 2 && matches([press[0]], code: 58, keysym: 0, modifiers: 32, state: 1, locks: 1)
              && matches([press[1]], code: 58, keysym: 0, modifiers: 32, state: 0, locks: 1), "else it is a press and a release")
        check(matches(plain.key(0, down: true, flags: .maskAlphaShift, iso: false, text: us), code: 30, keysym: 0x41, modifiers: 32, state: 1, locks: 1),
              "and letters carry the lock")
    }

    // MARK: - Pointer

    static func scroll(_ dx: Double, _ dy: Double, precise: Bool = true, _ phase: NSEvent.Phase, momentum: NSEvent.Phase = []) -> [[Double]] {
        WirePointer.scroll(dx: dx, dy: dy, precise: precise, phase: phase, momentum: momentum).map { message in
            ["dx", "dy"].map { message[$0] as? Double ?? .nan } + ["phase", "source"].map { Double(message[$0] as? Int ?? -1) }
        }
    }

    static func pointerTests() {
        check((0...7).map(WirePointer.button) == [272, 273, 274, 275, 276, 277, 278, 279] && WirePointer.button(8) == nil,
              "the first eight buttons are BTN_LEFT to BTN_TASK")
        let size = CGSize(width: 1920, height: 1080)
        check(WirePointer.normalized(CGPoint(x: 960, y: 270), in: size, clamped: false) == CGPoint(x: 0.5, y: 0.25), "positions are 0 to 1")
        check(WirePointer.normalized(CGPoint(x: 1920, y: 10), in: size, clamped: false) == nil
              && WirePointer.normalized(CGPoint(x: -1, y: 10), in: size, clamped: false) == nil, "beside the picture the pointer is the Mac's")
        check(WirePointer.normalized(CGPoint(x: 2500, y: -40), in: size, clamped: true) == CGPoint(x: 1, y: 0), "a drag stays at the edge")

        check(scroll(0, 1, precise: false, []) == [[0, 15, 2, 1]], "a wheel step is 15 pixels without a gesture")
        check(scroll(0, 0.1, precise: false, []) == [[0, 15, 2, 1]] && scroll(0, -2.4, precise: false, []) == [[0, -45, 2, 1]]
              && scroll(-0.1, 0, precise: false, []) == [[-15, 0, 2, 1]], "an accelerated notch is rounded away from zero to whole steps")
        check(scroll(0, 0, precise: false, []).isEmpty, "a wheel event without movement is not sent")
        check(scroll(2, -3.5, .began) == [[0, 0, 1, 2], [2, -3.5, 2, 2]], "a gesture begins without a delta")
        check(scroll(0, 0, .ended) == [[0, 0, 3, 2]] && scroll(0, 0, .cancelled) == [[0, 0, 4, 2]], "and ends or is cancelled the same way")
        check(scroll(0, 9, [], momentum: .changed).isEmpty, "momentum stays here")
        check(scroll(0, 0.25, []) == [[0, 0.25, 0, 3]], "a precise wheel without a gesture is continuous")
    }

    static func pointerCaptureTests() {
        var state = PointerCaptureState()
        check(!state.captured && !state.remoteLocked && !state.suppressed && !state.canToggle,
              "a new view neither captures nor remembers a lock")
        state.setPointerInside(true)
        state.setRemoteLocked(true)
        state.setTakesInput(true)
        state.toggleManual()
        check(!state.captured && !state.canToggle, "no capture without negotiated motion")
        state.setCanCapture(true)
        check(state.mode == .automatic, "negotiated motion enables an eligible remote lock")

        state.setPointerInside(false)
        check(state.captured, "leaving the tracked area does not break active capture")
        state.setRemoteLocked(false)
        check(!state.captured && !state.suppressed, "remote unlock releases automatic capture")
        state.setRemoteLocked(true)
        check(!state.captured && state.canToggle, "a lock cannot capture over the title bar or beside the picture")
        state.setPointerInside(true)
        check(state.mode == .automatic, "entering the picture with a pending lock captures the pointer")

        state.setTakesInput(false)
        state.toggleManual()
        check(!state.captured && !state.canToggle && state.remoteLocked && !state.suppressed,
              "Cmd-Tab, a sheet or an overlay releases capture without suppressing the lock")
        state.setPointerInside(false)
        state.setTakesInput(true)
        check(!state.captured, "returning with the pointer over the title bar does not capture")
        state.setPointerInside(true)
        state.setTakesInput(false)
        state.setTakesInput(true)
        check(state.mode == .automatic, "returning to the focused picture resumes automatic capture")

        state.setLiveResize(true)
        state.toggleManual()
        state.setPointerInside(true)
        check(!state.captured && !state.canToggle && state.remoteLocked && !state.suppressed,
              "live resize releases capture and blocks recapture during the drag")
        state.setLiveResize(false)
        check(state.mode == .automatic, "ending live resize over the picture restores capture")

        state.toggleManual()
        check(!state.captured && state.suppressed, "the shortcut suppresses the current lock")
        state.setRemoteLocked(true)
        state.setPointerInside(false)
        state.setPointerInside(true)
        state.setTakesInput(false)
        state.setTakesInput(true)
        state.setLiveResize(true)
        state.setLiveResize(false)
        check(!state.captured && state.suppressed, "duplicate lock, pointer entry, focus and resize preserve suppression")
        state.setRemoteLocked(false)
        check(!state.captured && !state.suppressed, "unlock clears suppression")
        state.setRemoteLocked(true)
        check(state.mode == .automatic, "the next lock can capture again")
        state.toggleManual()
        state.setPointerInside(false)
        state.toggleManual()
        check(state.mode == .automatic && !state.suppressed, "the shortcut can recapture during the same lock even from outside")
        state.setRemoteLocked(false)
        check(!state.captured, "manually resuming a lock still releases on unlock")

        state.toggleManual()
        check(state.mode == .manual, "the shortcut captures manually outside the picture when there is no lock")
        state.toggleManual()
        check(!state.captured && !state.suppressed, "releasing with no lock does not suppress the next lock")
        state.toggleManual()
        state.setRemoteLocked(true)
        state.setRemoteLocked(false)
        check(state.mode == .manual, "a lock and unlock leave pre-existing manual capture intact")
        state.setTakesInput(false)
        state.setTakesInput(true)
        check(!state.captured, "manual capture releases on focus loss and does not resume by itself")
        state.toggleManual()
        state.setLiveResize(true)
        state.setLiveResize(false)
        check(!state.captured, "manual capture also releases on live resize")

        state.setPointerInside(true)
        state.setRemoteLocked(true)
        state.setCanCapture(false)
        check(!state.captured && !state.canToggle && state.remoteLocked, "losing motion support releases capture")
        state.setCanCapture(true)
        check(state.mode == .automatic, "restoring motion support can re-engage a lock")
        state.toggleManual()
        state.setCanCapture(false)
        check(!state.suppressed, "losing motion support clears suppression as well")
        state.setCanCapture(true)
        state.endSession()
        check(!state.captured && !state.remoteLocked && !state.suppressed, "ending an active session clears the lock and capture")
        state.setRemoteLocked(true)
        state.toggleManual()
        state.endSession()
        state.setPointerInside(true)
        check(!state.captured && !state.remoteLocked && !state.suppressed, "an ended session leaves no lock or suppression for the next one")
        state.setRemoteLocked(true)
        check(state.mode == .automatic, "a new session can capture on its first lock")
        state.setRemoteLocked(false)
        state.toggleManual()
        state.endSession()
        check(!state.captured, "session end also releases manual capture")
    }

    // A connection that takes `room` movements and always takes everything else.
    static func movementTests() {
        var movements = Movements(), room = 1
        var wire: [String] = []
        func write(_ message: [String: Any]) {
            let numbers = ["x", "y", "dx", "dy"].compactMap { message[$0] as? Double }.map { String($0) }
            wire.append(([message["type"] as? String ?? "?"] + numbers).joined(separator: " "))
        }
        func offer(_ message: [String: Any]) -> Bool {
            guard room > 0 else { return false }
            room -= 1
            write(message)
            return true
        }
        func click() {
            movements.flush(write)
            write(["type": "button"])
        }
        func pointer(_ x: Double) { movements.add(.pointer(CGPoint(x: x, y: 0.5)), offer: offer) }
        func motion(_ dx: Double, _ dy: Double) { movements.add(.motion(CGPoint(x: dx, y: dy)), offer: offer) }

        pointer(0.1)
        check(wire == ["pointer 0.1 0.5"] && movements.waiting.isEmpty, "a movement the connection takes does not wait")
        pointer(0.2); pointer(0.3); pointer(0.4)
        check(wire.count == 1 && movements.waiting == [.pointer(CGPoint(x: 0.4, y: 0.5))], "of refused positions only the newest waits")
        click()
        check(wire.suffix(2) == ["pointer 0.4 0.5", "button"] && movements.waiting.isEmpty, "and goes out before the click")
        click()
        check(wire.last == "button" && wire.count == 4, "a click without a waiting movement goes alone")

        wire = []
        motion(3, -1); motion(4, 0.5); motion(-2, 0)
        check(wire.isEmpty && movements.waiting == [.motion(CGPoint(x: 5, y: -0.5))], "refused relative movements add up")
        room = 1
        motion(1, 1)
        check(wire == ["motion 6.0 0.5"] && movements.waiting.isEmpty, "and go out together with the next one")
        motion(10, 0)
        click()
        check(wire.suffix(2) == ["motion 10.0 0.0", "button"], "or before a click")

        wire = []
        pointer(0.5); motion(2, 2); motion(1, 1); pointer(0.6); pointer(0.7)
        check(movements.waiting.count == 3, "capturing the pointer in between keeps the order")
        room = 2
        pointer(0.8)
        check(wire == ["pointer 0.5 0.5", "motion 3.0 3.0"] && movements.waiting == [.pointer(CGPoint(x: 0.8, y: 0.5))],
              "what does not fit goes on waiting")

        wire = []
        movements = Movements()
        motion(Movements.motionLimit, 0); motion(5, 0)
        movements.flush(write)
        check(wire == ["motion 100000.0 0.0", "motion 5.0 0.0"], "no message carries more than the other end accepts, and nothing is lost")
    }

    // MARK: - Colour

    static func near(_ value: SIMD3<Float>, _ expected: SIMD3<Float>) -> Bool { simd_reduce_max(simd_abs(value - expected)) < 0.5 / 255 }

    static func gamepadTests() {
        let masks = [GamepadState.Button.south, .east, .west, .north, .leftShoulder, .rightShoulder,
                     .select, .start, .home, .leftThumb, .rightThumb].map(\.mask)
        check(GamepadState.maxControllers == 4 && GamepadState.Button.allCases.count == 11
              && masks == (0..<11).map { UInt16(1) << $0 }, "gamepad uses the four slots and eleven evdev button bits")
        check([-2, -1, 0, 1, 2].map { GamepadState.stick($0) } == [-32768, -32768, 0, 32767, 32767],
              "stick clamping uses the entire signed evdev range")
        check([-2, 0, 0.5, 1, 2].map(GamepadState.trigger) == [0, 0, 16384, 32767, 32767],
              "triggers clamp and scale to an unsigned value from 0 to 32767")
        check([Float.nan, .infinity, -.infinity].allSatisfy {
            GamepadState.stick($0) == 0 && GamepadState.stick($0, invert: true) == 0 && GamepadState.trigger($0) == 0
        }, "nonfinite stick and trigger samples are neutral")
        let hats = [(false, false), (true, false), (false, true), (true, true)].map {
            GamepadState.hat(negative: $0.0, positive: $0.1)
        }
        check(hats == [0, -1, 1, 0], "d-pad directions use signed hat axes and opposing directions cancel")

        let state = GamepadState.snapshot(buttons: masks.reduce(0, |), left: (1, 1), right: (-1, -1),
                                          triggers: (0.5, 1), hx: hats[1], hy: hats[2])
        let maximum = "{\"buttons\":2047,\"hx\":-1,\"hy\":1,\"id\":3,\"lt\":16384,\"lx\":32767,\"ly\":-32768,\"rt\":32767,\"rx\":-32768,\"ry\":32767,\"type\":\"gamepadState\"}"
        let neutral = "{\"buttons\":0,\"hx\":0,\"hy\":0,\"id\":0,\"lt\":0,\"lx\":0,\"ly\":0,\"rt\":0,\"rx\":0,\"ry\":0,\"type\":\"gamepadState\"}"
        do {
            check(try Wire.json(state.message(id: 3)) == Data(maximum.utf8),
                  "gamepad state carries exactly the wire fields, with down positive on both sticks")
            check(try Wire.json(GamepadState.neutral.message(id: 0)) == Data(neutral.utf8), "neutral gamepad releases every control")
            for (connected, rumble, json) in [
                (true, true, "{\"connected\":true,\"id\":2,\"rumble\":true,\"type\":\"gamepad\"}"),
                (true, false, "{\"connected\":true,\"id\":2,\"rumble\":false,\"type\":\"gamepad\"}"),
                (false, true, "{\"connected\":false,\"id\":2,\"type\":\"gamepad\"}")
            ] {
                check(try Wire.json(GamepadState.connectMessage(id: 2, connected: connected, rumble: rumble)) == Data(json.utf8),
                      "gamepad announces rumble support only on connect (connected: \(connected), rumble: \(rumble))")
            }
            let object = try Wire.object(Data(#"{"type":"gamepadRumble","id":3,"strong":65535,"weak":32768,"duration":65535}"#.utf8))
            let rumble = try GamepadRumble(object)
            check(rumble?.id == 3 && rumble?.strong == 65535 && rumble?.weak == 32768 && rumble?.durationMs == 65535,
                  "rumble parses both motors and the exact millisecond duration")
            check(try GamepadRumble(["type": "gamepadRumble", "id": 0, "strong": 0, "weak": 0, "duration": 0])?.durationMs == 0,
                  "rumble accepts zero duration and motor levels")
            check(try GamepadRumble(["type": "pong"]) == nil, "rumble ignores other message types")
            for field in ["id", "strong", "weak", "duration"] {
                let invalidValues: [Any] = [-1, field == "id" ? 4 : 65536, true, "0", 1.25, Double.nan, Double.infinity, NSNull()]
                for invalid in invalidValues {
                    var bad = object
                    bad[field] = invalid
                    check(throwing { _ = try GamepadRumble(bad) }, "rumble refuses \(field) = \(invalid)")
                }
                var missing = object
                missing[field] = nil
                check(throwing { _ = try GamepadRumble(missing) }, "rumble requires \(field)")
            }
        } catch { check(false, "gamepad protocol: \(error)") }
    }

    static func gamepadQueueTests() {
        var queue = GamepadQueue(), available = true
        var reliable: [[String: Int]] = [], droppable: [[String: Int]] = []
        var attempts = 0
        let fields: ([String: Any]) -> [String: Int] = { $0.compactMapValues { $0 as? Int } }
        func offer(_ object: [String: Any]) -> Bool {
            attempts += 1
            guard available else { return false }
            droppable.append(fields(object))
            return true
        }
        func send(_ object: [String: Any]) { reliable.append(fields(object)) }
        func add(_ state: GamepadState, _ id: Int = 0) { queue.add(state, id: id, offer: offer, send: send) }

        add(.neutral)
        var state = GamepadState.neutral
        state.lx = 20
        add(state)
        add(state)
        check(attempts == 1 && droppable.map { $0["lx"] } == [20] && reliable.isEmpty && !queue.hasPending,
              "neutral start and repeated sent state are silent; analog uses the droppable path")
        available = false
        for x: Int16 in [22, 23, 24] { state.lx = x; add(state) }
        var other = GamepadState.neutral
        other.rt = 100
        add(other, 1)
        check(queue.hasPending && droppable.count == 1 && reliable.isEmpty, "busy link retains the latest analog state per slot")
        available = true
        queue.drain(offer)
        check(!queue.hasPending && droppable.suffix(2).map { $0["id"] } == [0, 1]
              && droppable.dropLast().last?["lx"] == 24 && droppable.last?["rt"] == 100,
              "drain sends one newest snapshot per waiting slot")

        available = false
        state.lx = 40; add(state)
        other.rt = 110; add(other, 1)
        state.buttons = GamepadState.Button.south.mask; add(state)
        check(reliable.count == 2 && reliable.first?["buttons"] == 1 && reliable.first?["lx"] == 40
              && reliable.last?["id"] == 1 && reliable.last?["rt"] == 110 && !queue.hasPending,
              "button edge bypasses backpressure with current axes and flushes waiting slots")
        state.buttons = 0; add(state)
        state.hx = -1; add(state)
        state.hy = 1; add(state)
        check(reliable.count == 5 && reliable.dropFirst(2).first?["buttons"] == 0
              && reliable.last?["hx"] == -1 && reliable.last?["hy"] == 1,
              "button release and either hat axis go through the reliable path")

        var newer = other
        newer.rt = 150; add(newer, 1)
        add(other, 1)
        check(!queue.hasPending, "reverting to the last sent state discards stale pending input")
        add(newer, 1)
        queue.neutralize(1, send: send)
        queue.neutralize(1, send: send)
        check(reliable.count == 6 && reliable.last == fields(GamepadState.neutral.message(id: 1)) && !queue.hasPending,
              "focus loss discards pending input and reliably neutralizes a held analog control once")
        state.lx = 90; add(state)
        queue.remove(0)
        add(.neutral)
        check(!queue.hasPending && reliable.count == 6, "disconnect clears queued and previously sent state for slot reuse")
    }

    static func colourTests() {
        let half = SIMD2<Float>(0.5, 0.5)
        let limited = ColourMatrix(.bt709, fullRange: false, chromaScale: half)
        func bytes(_ y: Float, _ cb: Float, _ cr: Float) -> SIMD3<Float> { SIMD3(y, cb, cr) / 255 }
        check(near(limited.rgb(bytes(16, 128, 128)), SIMD3(0, 0, 0)) && near(limited.rgb(bytes(235, 128, 128)), SIMD3(1, 1, 1)),
              "limited range black and white are exact")
        // Rec. ITU-R BT.709 limited range 8-bit codes of the primaries.
        let error = simd_reduce_max(simd_abs(limited.rgb(bytes(63, 102, 240)) - SIMD3(1, 0, 0)))
        check(error < 2.0 / 255, "decodes BT.709 red")
        check(simd_reduce_max(simd_abs(limited.rgb(bytes(32, 240, 118)) - SIMD3(0, 0, 1))) < 2.0 / 255, "decodes BT.709 blue")
        let full = ColourMatrix(.bt601, fullRange: true, chromaScale: SIMD2(1, 1))
        check(near(full.rgb(bytes(255, 128, 128)), SIMD3(1, 1, 1)) && near(full.rgb(bytes(100, 128, 128)), SIMD3(repeating: 100.0 / 255)),
              "full range grey is unchanged")
        check(near(full.rgb(bytes(76.245, 84.97, 255.5)), SIMD3(1, 0, 0)), "decodes BT.601 full range red")
        check(MemoryLayout<ColourMatrix>.stride == 80 && MemoryLayout<ColourMatrix>.alignment == 16
              && MemoryLayout<ColourMatrix>.offset(of: \.matrix) == 0 && MemoryLayout<ColourMatrix>.offset(of: \.offset) == 48
              && MemoryLayout<ColourMatrix>.offset(of: \.chromaScale) == 64
              && MemoryLayout<ColourMatrix>.offset(of: \.chromaOffset) == 72, "has the layout the shader reads")

        let cases: [(CFString?, SIMD2<Float>)] = [
            (kCVImageBufferChromaLocation_Left, SIMD2(0.25, 0)),
            (kCVImageBufferChromaLocation_Center, .zero),
            (kCVImageBufferChromaLocation_TopLeft, SIMD2(0.25, 0.25)),
            (kCVImageBufferChromaLocation_Top, SIMD2(0, 0.25)),
            (kCVImageBufferChromaLocation_BottomLeft, SIMD2(0.25, -0.25)),
            (kCVImageBufferChromaLocation_Bottom, SIMD2(0, -0.25)),
            (kCVImageBufferChromaLocation_DV420, SIMD2(0.25, 0)), // Progressive fallback.
            (nil, SIMD2(0.25, 0))
        ]
        for (location, expected) in cases {
            let name = location.map { $0 as String }
            check(ColourMatrix.chromaOffset(for: half, location: name) == expected, "4:2:0 phase: \(name ?? "absent")")
            check(ColourMatrix.chromaOffset(for: SIMD2(1, 1), location: name) == .zero, "4:4:4 has no siting offset")
        }
        func sample(_ from: SIMD2<Float>, _ location: CFString?) -> SIMD2<Float> {
            let colour = ColourMatrix(.bt709, fullRange: false, chromaScale: half, chromaLocation: location.map { $0 as String })
            return from * colour.chromaScale + colour.chromaOffset
        }
        for (luma, chroma) in [(Float(0.5), Float(0.5)), (1.5, 1.0), (2.5, 1.5)] {
            check(sample(SIMD2(luma, 1), kCVImageBufferChromaLocation_Left) == SIMD2(chroma, 0.5),
                  "Left aligns even luma columns and interpolates at odd columns")
        }
        check(sample(SIMD2(1, 1), kCVImageBufferChromaLocation_Center) == SIMD2(0.5, 0.5)
              && sample(SIMD2(0.5, 0.5), kCVImageBufferChromaLocation_Center) == SIMD2(0.25, 0.25),
              "Center aligns halfway between the luma centers on both axes")
        check(sample(SIMD2(2.5, 0.5), kCVImageBufferChromaLocation_TopLeft) == SIMD2(1.5, 0.5),
              "TopLeft aligns with the top-left luma center of each sample")
        check(sample(SIMD2(0.5, 1), nil) == SIMD2(0.5, 0.5), "missing attachment uses Left, not Center")
    }
}
