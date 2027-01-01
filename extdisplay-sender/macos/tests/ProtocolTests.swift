// SPDX-License-Identifier: GPL-3.0-or-later
// Protocol and input-validation tests. Nothing here creates a display, reads
// the screen, posts an event or touches TCC: RemoteInput records the CGEvents
// it would post through an injected sink.
import CoreGraphics
import CoreMedia
import CryptoKit
import Foundation

final class Recorder {
    var events: [CGEventType] = []
    var posted: [CGEvent] = []
}

@main
enum ProtocolTests {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        if condition {
            print("PASS: \(name)")
        } else {
            failures += 1
            print("FAIL: \(name)")
        }
    }

    static func expectThrow(_ name: String, _ body: () throws -> Void) {
        do {
            try body()
            check(false, name)
        } catch {
            check(true, name)
        }
    }

    static func hello(_ json: String) throws -> Panel {
        try Panel(hello: Wire.object(Data(json.utf8)))
    }

    // The exact text extdisplay-protocol.c emits for a 1920x1200 @2x H.264 panel.
    static let receiverHello = """
    {"type":"hello","pv":3,"locachy":1,"device":"LOCachy","pixelsWide":1920,"pixelsHigh":1200,"scale":2.000,"panel":{"width":1920,"height":1200,"scale":2.000},"displayMaxFrameRate":60,"extendedOnly":true,"videoCaps":[{"codec":"h264","maxWidth":4096,"maxHeight":4096,"maxFramesPerSecond":60}],"input":["key","button","cancel","pointer","scroll"]}
    """

    static func main() {
        panelTests()
        frameTests()
        lobbyTests()
        viewTests()
        updateLobbyTests()
        frameWindowTests()
        rememberTests()
        annexBTests()
        inputTests()
        pairingTests()
        pairingDigitTests()
        nameTests()
        pairingWireTests()
        scrollSemanticTests()
        trackpadPinchTests()
        dockSwipeTests()
        edgeScrollTests()
        gestureTapAndValidationTests()
        modifierTransitionTests()
        modifierRepeatTests()
        commandSideTests()
        capsLockTests()
        capsLockSyncTests()
        physicalAndVirtualHidTests()
        tabletAndTouchTests()
        multiSessionTests()
        if failures == 0 {
            print("PASS: all protocol tests")
            exit(0)
        }
        print("FAIL: \(failures) protocol test(s)")
        exit(1)
    }

    static func panelTests() {
        do {
            let panel = try hello(receiverHello)
            check(panel.width == 1920 && panel.height == 1200 && panel.scale == 2 && panel.fps == 60 && panel.codec == "h264",
                  "accepts the exact receiver hello")
        } catch {
            check(false, "accepts the exact receiver hello: \(error)")
        }
        do {
            let named = try hello(receiverHello
                .replacingOccurrences(of: "\"device\":\"LOCachy\"", with: "\"device\":\"LOCachy\",\"host\":\"cf-fv1\",\"model\":\"CF-FV1RFAAS\""))
            check(named.identityKey == "host=cf-fv1|model=CF-FV1RFAAS|panel=1920x1200",
                  "keys receiver identity by sanitized host, model, and panel dimensions")
            let fallback = try hello(receiverHello)
            check(fallback.identityKey == "device=LOCachy|panel=1920x1200",
                  "falls back to device and panel dimensions when host/model are absent")
        } catch {
            check(false, "receiver identity keying: \(error)")
        }
        do {
            let native = try hello(receiverHello
                .replacingOccurrences(of: "\"width\":1920,\"height\":1200,\"scale\":2.000", with: "\"width\":2160,\"height\":1440,\"scale\":1.000")
                .replacingOccurrences(of: "\"pixelsWide\":1920,\"pixelsHigh\":1200", with: "\"pixelsWide\":2160,\"pixelsHigh\":1440"))
            check(native.width == 2160 && native.height == 1440 && native.scale == 2,
                  "computes exact 1:1 HiDPI geometry from a 2160x1440 handshake")
            let odd = try hello(receiverHello
                .replacingOccurrences(of: "\"width\":1920,\"height\":1200,\"scale\":2.000", with: "\"width\":1366,\"height\":768,\"scale\":1.000")
                .replacingOccurrences(of: "\"pixelsWide\":1920,\"pixelsHigh\":1200", with: "\"pixelsWide\":1366,\"pixelsHigh\":768"))
            check(odd.scale == 2, "enables HiDPI scaling for mainstream non-div4 panels (1366x768)")
            let tiny = try hello(receiverHello
                .replacingOccurrences(of: "\"width\":1920,\"height\":1200,\"scale\":2.000", with: "\"width\":320,\"height\":240,\"scale\":1.000")
                .replacingOccurrences(of: "\"pixelsWide\":1920,\"pixelsHigh\":1200", with: "\"pixelsWide\":320,\"pixelsHigh\":240"))
            check(tiny.scale == 1, "falls back to 1x for tiny sub-VGA panels")
        } catch {
            check(false, "computes exact geometry from handshake: \(error)")
        }
        do {
            // Comet Lake (Gen9.5): offers h264 + hevc420 (no 4:4:4) -> picks hevc420 at 60 fps.
            let cml = try hello(receiverHello
                .replacingOccurrences(of: "\"width\":1920,\"height\":1200", with: "\"width\":3840,\"height\":2160")
                .replacingOccurrences(of: "\"pixelsWide\":1920,\"pixelsHigh\":1200", with: "\"pixelsWide\":3840,\"pixelsHigh\":2160")
                .replacingOccurrences(of: "[{\"codec\":\"h264\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60}]",
                                      with: "[{\"codec\":\"h264\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60},{\"codec\":\"hevc420\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60}]"))
            check(cml.codec == "hevc420" && cml.streamCodec == "hevc" && cml.fps == 60,
                  "negotiates hevc420 at 4K60 when receiver offers h264+hevc420")
            // Ice Lake (Gen11+): offers h264 + hevc420 + hevc444 + hevc -> picks hevc444.
            let icl = try hello(receiverHello
                .replacingOccurrences(of: "[{\"codec\":\"h264\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60}]",
                                      with: "[{\"codec\":\"h264\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60},{\"codec\":\"hevc420\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60},{\"codec\":\"hevc444\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60},{\"codec\":\"hevc\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60}]"))
            check(icl.codec == "hevc444" && icl.streamCodec == "hevc",
                  "prefers hevc444 when hardware supports HEVC 4:4:4")
            // Optional input capabilities do not change the required profile.
            let withDirect = try hello(receiverHello.replacingOccurrences(of: "\"scroll\"]", with: "\"scroll\",\"touch\",\"tablet\",\"gesture\"]"))
            let selected = Wire.optionalCapabilities.filter { withDirect.supportedInput.contains($0) }
            check(Set(selected) == ["touch", "tablet", "gesture"] && !Wire.capabilities.contains("gesture"),
                  "negotiates optional touch, tablet and gesture when offered by the receiver")
        } catch {
            check(false, "codec and input capability negotiation: \(error)")
        }
        expectThrow("rejects receivers with only unsupported codecs") {
            _ = try hello(receiverHello.replacingOccurrences(of: "\"codec\":\"h264\"", with: "\"codec\":\"vp9\""))
        }
        expectThrow("rejects a missing scroll capability") {
            _ = try hello(receiverHello.replacingOccurrences(of: ",\"scroll\"", with: ""))
        }
        expectThrow("rejects extendedOnly=false") {
            _ = try hello(receiverHello.replacingOccurrences(of: "\"extendedOnly\":true", with: "\"extendedOnly\":false"))
        }
        expectThrow("rejects protocol version 2") {
            _ = try hello(receiverHello.replacingOccurrences(of: "\"pv\":3", with: "\"pv\":2"))
        }
        func sized(_ width: Int, _ height: Int, rate: Int = 60, codec: String = "hevc420") throws -> Panel {
            try hello(receiverHello
                .replacingOccurrences(of: "\"width\":1920,\"height\":1200", with: "\"width\":\(width),\"height\":\(height)")
                .replacingOccurrences(of: "\"displayMaxFrameRate\":60", with: "\"displayMaxFrameRate\":\(rate)")
                .replacingOccurrences(of: "\"codec\":\"h264\",\"maxWidth\":4096,\"maxHeight\":4096,\"maxFramesPerSecond\":60",
                                      with: "\"codec\":\"\(codec)\",\"maxWidth\":8192,\"maxHeight\":8192,\"maxFrameRate\":\(rate)"))
        }
        do {
            let widest = try sized(8192, 4608)
            let tall = try sized(4320, 7680)
            check(widest.width == 8192 && widest.height == 4608 && tall.height == 7680 && Wire.maxPixels == 8192 * 4608,
                  "accepts a panel up to 8192 a side and 8192x4608 pixels (EXTDISPLAY_DIM_MAX, EXTDISPLAY_PIXELS_MAX)")
        } catch {
            check(false, "accepts a panel up to 8192 a side: \(error)")
        }
        for (width, height) in [(8194, 1200), (1920, 8194), (62, 1200), (8192, 4610)] {
            expectThrow("rejects a \(width)x\(height) panel") { _ = try sized(width, height) }
        }
        do {
            let fast = try sized(1920, 1200, rate: 240), slow = try sized(1920, 1200, rate: 48)
            check(fast.fps == Panel.virtualDisplayRate && slow.fps == 48,
                  "sends at most the receiver's displayMaxFrameRate and the virtual display's own rate")
        } catch {
            check(false, "reads displayMaxFrameRate up to 240: \(error)")
        }
        for rate in [0, 241] {
            expectThrow("rejects displayMaxFrameRate \(rate)") { _ = try sized(1920, 1200, rate: rate) }
        }
        do {
            // 4096x2304 exceeds H.264 level 5.2 at 60 fps; the rate must drop.
            let big = try hello(receiverHello
                .replacingOccurrences(of: "\"width\":1920,\"height\":1200", with: "\"width\":4096,\"height\":2304"))
            check(big.fps == 55, "lowers the rate for a 4096x2304 panel to the H.264 macroblock limit")
        } catch {
            check(false, "lowers the rate for a 4096x2304 panel: \(error)")
        }
    }

    static func frameTests() {
        do {
            let frame = try Wire.frame(Data("{\"type\":\"ping\"}".utf8))
            var reader = FrameReader()
            var received: [Data] = []
            try reader.feed(frame.prefix(5)) { received.append($0) }
            try reader.feed(frame.dropFirst(5)) { received.append($0) }
            check(received.count == 1 && received[0] == Data("{\"type\":\"ping\"}".utf8),
                  "reassembles a frame split across reads")
        } catch {
            check(false, "reassembles a frame split across reads: \(error)")
        }
        do {
            let one = try Wire.frame(Data("{\"type\":\"a\"}".utf8))
            let two = try Wire.frame(Data("{\"type\":\"b\"}".utf8))
            var reader = FrameReader()
            var count = 0
            try reader.feed(one + two) { _ in count += 1 }
            check(count == 2, "delivers two frames packed in one read")
        } catch {
            check(false, "delivers two frames packed in one read: \(error)")
        }
        var zero = FrameReader()
        expectThrow("rejects a zero-length control frame") {
            try zero.feed(Data([0, 0, 0, 0])) { _ in }
        }
        expectThrow("a poisoned stream stays poisoned") {
            try zero.feed(Data([0, 0, 0, 2, 0x7b, 0x7d])) { _ in }
        }
        var oversized = FrameReader()
        expectThrow("rejects a control frame above the control limit") {
            try oversized.feed(Data([0, 0, 0x80, 0x00])) { _ in }
        }
        do {
            // The way a view reads: the header, then the payload in the parts asked for.
            var reader = FrameReader(limit: Wire.maxFrame)
            var pictures: [Data] = []
            let small = Data([0, 0, 0, 1, 0x40]) + Data(repeating: 7, count: 100_000)
            let big = Data((0..<(3 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
            let stream = try Wire.frame(small) + Wire.frame(big)
            var at = 0, reads = 0
            while at < stream.count {
                let next = min(reader.missing, 256 * 1024)
                try reader.feed(Data(stream[at..<at + next])) { pictures.append($0) }
                at += next
                reads += 1
            }
            check(pictures == [small, big] && pictures.allSatisfy { $0.startIndex == 0 } && reader.missing == 4,
                  "delivers video messages above the control limit complete and with indices from 0")
            check(reads == 1 + 1 + 1 + 12, "asks for exactly the bytes missing from the header or the payload")

            // One read that is the whole payload is passed on without a copy.
            let chunk = small
            var same = false
            try reader.feed(Data([0, 1, 0x86, 0xa5])) { _ in }
            try reader.feed(chunk) { payload in
                same = payload.withUnsafeBytes { a in chunk.withUnsafeBytes { b in a.baseAddress == b.baseAddress } }
            }
            check(small.count == 0x186a5 && same, "hands on a payload that arrived in one read as it is")

            // Any other split gives the same messages.
            var bytewise = FrameReader(limit: Wire.maxFrame)
            var parts: [Data] = []
            for byte in try Wire.frame(Data("{}".utf8)) + Wire.frame(Data([1])) { try bytewise.feed(Data([byte])) { parts.append($0) } }
            check(parts == [Data("{}".utf8), Data([1])], "reassembles messages from single bytes")
        } catch {
            check(false, "video framing: \(error)")
        }
        var tooLong = FrameReader(limit: Wire.maxFrame)
        expectThrow("rejects a video message above 8 MiB by its length alone") {
            try tooLong.feed(Data([0, 0x80, 0, 1])) { _ in }
        }
        check(Wire.isControl(Data(#"{"type":"ping"}"#.utf8)) && !Wire.isControl(Data([0, 0, 0, 1, 0x65]))
              && !Wire.isControl(Data(#"{"cap":1,"snd":2}"#.utf8) + Data([0, 0, 0, 1, 0x65]))
              && !Wire.isControl(Data([0x7b]) + Data(repeating: 0x20, count: Wire.maxControl)) && !Wire.isControl(Data()),
              "tells control messages from video as OpenDisplay does, also after a telemetry prefix")
        expectThrow("rejects a NUL byte inside control JSON") {
            _ = try Wire.object(Data([0x7b, 0x00, 0x7d]))
        }
        expectThrow("rejects a control payload that does not start with an object") {
            _ = try Wire.object(Data("[]".utf8))
        }
        check(Wire.maxFrame == 8 * 1024 * 1024, "Wire.maxFrame is 8 MiB matching receiver")
        do {
            let fiveMiB = Data(repeating: 0xab, count: 5 * 1024 * 1024)
            let framed = try Wire.frame(fiveMiB)
            let prefixLen = framed.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            check(framed.count == fiveMiB.count + 4 && prefixLen == fiveMiB.count,
                  "frames a 5 MiB video payload cleanly within the 8 MiB limit")
        } catch {
            check(false, "frames a 5 MiB video payload cleanly: \(error)")
        }
    }

    static func lobbyTests() {
        func object(_ json: String) throws -> [String: Any] { try Wire.object(Data(json.utf8)) }
        let waiting = #"{"type":"held","showing":""}"#
        let showingA = #"{"type":"held","showing":"Host \"A\""}"#
        let showingB = #"{"type":"held","showing":"Host B"}"#
        let replaced = #"{"type":"replaced","by":"Host B"}"#
        do {
            var session = ReceiverSession.greeting
            check(!session.send(.request) && !session.send(.release), "sends neither lobby command before the greeting")
            let first = try session.receive(object(waiting))
            check(first == .held(showing: "") && !session.isActive, "accepts an empty held greeting without starting a session")
            let update = try session.receive(object(showingA))
            check(update == .held(showing: "Host \"A\"") && session == .held(showing: "Host \"A\""),
                  "updates the displayed name on the same held connection and unescapes JSON")
            check(!session.send(.release) && session.send(.request) && !session.isActive,
                  "only permits request while held and waits for hello")
            let panel = try hello(receiverHello)
            let start = try session.receive(object(receiverHello))
            check(start == .start(panel) && session.isActive && !session.send(.request),
                  "starts a normal session when hello follows held")
            let replacement = try session.receive(object(replaced))
            check(replacement == .redial(.replaced(by: "Host B")) && session == .ended,
                  "reports replacement as a quiet end with redial and the new host name")
            session = .greeting
            let heldAgain = try session.receive(object(showingB))
            check(heldAgain == .held(showing: "Host B") && !session.isActive, "a new connection after replacement can stay held")

            session = .greeting
            let direct = try session.receive(object(receiverHello))
            check(direct == .start(panel), "still starts on hello as the first frame")
            // Wire state is per TLS connection: hello on the cable can arrive
            // before replacement arrives on LAN, with no change to lobby rules.
            var lan = ReceiverSession.greeting
            var cable = ReceiverSession.greeting
            let hostID = "0123456789abcdef0123456789abcdef"
            let lanStart = try lan.receive(object(receiverHello), storedHostID: hostID)
            let cableHeld = try cable.receive(object(showingA), storedHostID: hostID)
            let cableStart = try cable.receive(object(receiverHello), storedHostID: hostID)
            let lanEnd = try lan.receive(object(#"{"type":"replaced","by":"Host A"}"#), storedHostID: hostID)
            check(cableHeld == .held(showing: "Host \"A\"") && lanStart == cableStart
                  && lanEnd == .redial(.replaced(by: "Host A")) && lan == .ended
                  && cable.isActive && !cable.send(.request) && cable.send(.release),
                  "same-host LAN replacement leaves the cable session independent and preserves the paired panel")
            let anonymous = try session.receive(object(#"{"type":"replaced","by":""}"#))
            check(anonymous == .redial(.replaced(by: "")), "accepts an unnamed replacement host")
            for firstProgress in [ReceiverSession.ReleaseProgress.sent, .peerClosed] {
                session = .active(panel)
                check(session.send(.release) && !session.isActive && !session.send(.release) && !session.send(.request),
                      "permits one release and stops session traffic while disconnecting")
                let secondProgress: ReceiverSession.ReleaseProgress = firstProgress == .sent ? .peerClosed : .sent
                check(session.releaseProgress(firstProgress) == nil && session.releaseProgress(secondProgress) == .released
                      && session == .ended, "redials after release send completion and peer closure in either order")
                session = .greeting
                let released = try session.receive(object(waiting))
                check(released == .held(showing: "") && !session.isActive, "a new connection after release can stay held")
            }

            for (command, exact) in [(LobbyCommand.request, #"{"type":"request"}"#), (.release, #"{"type":"release"}"#)] {
                let frame = try Wire.frame(command.payload)
                check(frame == Data([0, 0, 0, 18]) + Data(exact.utf8), "encodes exactly one compact \(command) frame")
            }
            check(LobbyCommand.rememberName("Desk \"A\"\\").payload
                  == Data(#"{"type":"remember-name","name":"Desk \"A\"\\"}"#.utf8),
                  "encodes remember-name in the documented key order with JSON escapes")
            for json in [#"{"type":"held"}"#, #"{"type":"held","showing":null}"#, #"{"type":"held","showing":42}"#,
                         #"{"type":"held","showing":"A","by":"B"}"#, #"{"type":"held","showing":"A\nB"}"#,
                         "{\"type\":\"held\",\"showing\":\"\(String(repeating: "x", count: 65))\"}"] {
                expectThrow("rejects malformed held: \(json)") {
                    var state = ReceiverSession.greeting
                    _ = try state.receive(object(json))
                }
            }
            for json in [#"{"type":"replaced"}"#, #"{"type":"replaced","by":false}"#,
                         #"{"type":"replaced","by":["A"]}"#, #"{"type":"replaced","by":"A","showing":"B"}"#] {
                expectThrow("rejects malformed replaced: \(json)") {
                    var state = ReceiverSession.active(panel)
                    _ = try state.receive(object(json))
                }
            }
            expectThrow("rejects replacement before hello") {
                var state = ReceiverSession.held(showing: "")
                _ = try state.receive(object(replaced))
            }
            expectThrow("rejects held in an active session") {
                var state = ReceiverSession.active(panel)
                _ = try state.receive(object(waiting))
            }
            expectThrow("rejects input as the first frame") {
                var state = ReceiverSession.greeting
                _ = try state.receive(object(#"{"type":"pointer","x":0.5,"y":0.5}"#))
            }
            expectThrow("rejects ping while held instead of replying") {
                var state = ReceiverSession.held(showing: "")
                _ = try state.receive(object(#"{"type":"ping"}"#))
            }
        } catch {
            check(false, "lobby flow: \(error)")
        }
    }

    // A view: the TLS identity asked for it, so the receiver speaks first.
    static func viewTests() {
        func object(_ json: String) throws -> [String: Any] { try Wire.object(Data(json.utf8)) }
        let viewing = #"{"type":"viewing"}"#
        let config = #"{"type":"streamConfig","codec":"hevc","width":1920,"height":1200,"framesPerSecond":120}"#
        do {
            var session = ReceiverSession(role: .view)
            check(session == .asking(held: false) && !session.isActive && !session.keepsAlive
                  && ReceiverSession(role: .display) == .greeting && ReceiverSession(role: .pairing) == .greeting,
                  "a view starts by waiting for the receiver's answer")
            check(!session.send(.request) && !session.send(.release) && !session.send(.rememberName("Mac")),
                  "sends no lobby command in a view")
            let granted = try session.receive(object(viewing))
            check(granted == .viewing && session == .viewing(streaming: false) && session.isActive && !session.keepsAlive,
                  "viewing opens the session for hello; silence counts only once the stream runs")
            let welcome = try session.receive(object(#"{"type":"welcome","locachy":1,"extended":true}"#))
            check(welcome == .viewControl && !session.keepsAlive, "hands welcome to the view side")
            let started = try session.receive(object(config))
            check(started == .viewControl && session.keepsAlive, "the first streamConfig starts the keepalive")
            for json in [#"{"type":"ping","t":1}"#, #"{"type":"screenState","on":false}"#, config] {
                let event = try session.receive(object(json))
                check(event == .viewControl && session == .viewing(streaming: true), "passes on \(json) in a view")
            }
            let closed = try session.receive(object(#"{"type":"closing"}"#))
            check(closed == .refused(.closing) && session == .ended, "closing ends a view on purpose")
            for refusal in ViewRefusal.allCases {
                if refusal != .closing {
                    var asked = ReceiverSession(role: .view)
                    let event = try asked.receive(object(#"{"type":"refused","reason":"\#(refusal.rawValue)"}"#))
                    check(event == .refused(refusal) && asked == .ended, "ends a view refused with \(refusal.rawValue)")
                }
                check(ViewRefusal(endReason: refusal.endReason) == refusal && refusal.words("Desk A").contains("Desk A"),
                      "recognizes the refusal \(refusal.rawValue) in the reason a view ended with, and names the receiver")
            }
            // These leave the view standing: it is dialed again when the screen is offered again.
            for end in ["Screen view disconnected (cable: peer closed)", "Screen view link lost (network path unviable)",
                        "Screen view session timed out (no peer data for 6.0s)", "Closed on this Mac"] {
                check(ViewRefusal(endReason: end) == nil, "does not take \(end) for a decision of the receiver")
            }
        } catch {
            check(false, "view flow: \(error)")
        }
        do {
            // Send mode: held until this Mac is chosen there, however long that takes.
            var session = ReceiverSession(role: .view)
            let first = try session.receive(object(#"{"type":"held"}"#))
            check(first == .held(showing: "") && session == .asking(held: true) && !session.isActive && !session.keepsAlive,
                  "held keeps a view waiting without a session")
            let named = try session.receive(object(#"{"type":"held","showing":"Desk B"}"#))
            check(named == .held(showing: "Desk B") && session == .asking(held: true), "takes the name of the computer that sees the screen")
            let granted = try session.receive(object(viewing))
            check(granted == .viewing && session == .viewing(streaming: false), "viewing may follow held at any time")
            for (json, refusal) in [(#"{"type":"closing"}"#, ViewRefusal.closing), (#"{"type":"refused","reason":"off"}"#, .off)] {
                var waiting = ReceiverSession.asking(held: true)
                let event = try waiting.receive(object(json))
                check(event == .refused(refusal) && waiting == .ended, "ends a held view with \(json)")
            }

            // The cable's session code in send mode: only to be remembered.
            var pairing = ReceiverSession(role: .pairing)
            _ = try pairing.receive(object(#"{"type":"held","showing":""}"#), role: .pairing)
            let asked = try pairing.receive(object(#"{"type":"remember"}"#), role: .pairing)
            check(asked == .remember && pairing.send(.rememberName("Mac")), "a computer in send mode can remember this Mac over the cable")
            for state in [ReceiverSession.greeting, .held(showing: "")] {
                expectThrow("never becomes a display of a computer in send mode") {
                    var session = state
                    _ = try session.receive(object(receiverHello), role: .pairing)
                }
            }
        } catch {
            check(false, "send mode flow: \(error)")
        }
        for json in [#"{"type":"held","showing":1}"#, #"{"type":"held","showing":"A","x":1}"#, #"{"type":"held","by":"A"}"#,
                     #"{"type":"viewing","x":1}"#, #"{"type":"refused"}"#, #"{"type":"refused","reason":"unknown"}"#,
                     #"{"type":"refused","reason":"closing"}"#, #"{"type":"closing"}"#,
                     #"{"type":"refused","reason":1}"#, #"{"type":"refused","reason":"off","name":"A"}"#,
                     #"{"type":"ping"}"#, receiverHello] {
            expectThrow("rejects as the answer to a view: \(json.prefix(60))") {
                var session = ReceiverSession(role: .view)
                _ = try session.receive(object(json))
            }
        }
        for json in [viewing, #"{"type":"refused","reason":"off"}"#] {
            expectThrow("rejects \(json) on a display connection") {
                var session = ReceiverSession(role: .display)
                _ = try session.receive(object(json))
            }
        }
    }

    static let grantHost = "0123456789abcdef0123456789abcdef"
    static let grantPeer = "00112233445566778899aabbccddeeff"
    static let grantPSK = "ffffffffffffffffffffffffffffffff"

    // Receiver-paced video: the hello flag, frameShown routing and the window
    // accounting the capture path runs under its lock.
    static func updateLobbyTests() {
        check(SessionRole.update.identityPrefix == "u" && SessionRole.update.label == "Update control",
              "update control has its own paired identity role")
        var session = ReceiverSession(role: .update)
        check(session == .askingUpdate && !session.isActive && !session.keepsAlive,
              "update control starts in the lobby without keepalive or commands")
        expectThrow("rejects update state before acceptance") { _ = try session.receiveUpdate(["type": "state"]) }
        let log: [String: Any] = ["type": "log", "job": 1, "start": true, "text": ""]
        expectThrow("rejects update log before acceptance") { _ = try session.receiveUpdate(log) }
        expectThrow("rejects reloading before acceptance") { _ = try session.receiveUpdate(["type": "reloading"]) }
        expectThrow("rejects updating with extra fields") { _ = try session.receiveUpdate(["type": "updating", "ready": true]) }
        check((try? session.receiveUpdate(["type": "updating"])) == .accepted && session == .updating
              && session.isActive && !session.keepsAlive, "accepted update control carries commands without application pings")
        check((try? session.receiveUpdate(["type": "state"])) == .state, "routes an authenticated state push to the update parser")
        check((try? session.receiveUpdate(log)) == .log, "routes an authenticated log push to the update parser")
        check((try? session.receiveUpdate(["type": "reloading"])) == .reloading, "routes the clean reload notice")
        check((try? session.receiveUpdate(["type": "closing"])) == .refused(.closing) && session == .ended,
              "closing terminates an accepted update channel")
        for (reason, refusal) in [("off", UpdateRefusal.off), ("scope", .scope), ("busy", .busy)] {
            session = ReceiverSession(role: .update)
            check((try? session.receiveUpdate(["type": "refused", "reason": reason])) == .refused(refusal)
                  && session == .ended && refusal.passesOverOpening == (refusal != .busy)
                  && (try? session.receiveUpdate(["type": "closing"])) == .ignore,
                  "update refusal \(reason) ends the lobby and retains its reason through closing")
        }
        session = ReceiverSession(role: .update)
        expectThrow("does not accept closing as an update refusal reason") {
            _ = try session.receiveUpdate(["type": "refused", "reason": "closing"])
        }
    }

    static func frameWindowTests() {
        func object(_ json: String) throws -> [String: Any] { try Wire.object(Data(json.utf8)) }
        func withFrameAck(_ value: String) -> String {
            receiverHello.replacingOccurrences(of: #""extendedOnly":true"#, with: #""frameAck":\#(value),"extendedOnly":true"#)
        }
        let shown = #"{"type":"frameShown"}"#
        check(Wire.frameWindow == 2, "the frame window is two video messages (EXTDISPLAY_FRAME_WINDOW)")
        do {
            let paced = try hello(withFrameAck("true"))
            let unpaced = try hello(receiverHello)
            let declined = try hello(withFrameAck("false"))
            check(paced.frameAck && !unpaced.frameAck && !declined.frameAck,
                  "reads frameAck from the receiver hello; absent or false keeps unpaced video")
            var session = ReceiverSession.greeting
            _ = try session.receive(object(withFrameAck("true")))
            let event = try session.receive(object(shown))
            check(event == .frameShown && session.isActive, "routes frameShown in an active session to the frame window")
            expectThrow("rejects frameShown with an extra field") {
                _ = try session.receive(object(#"{"type":"frameShown","t":1}"#))
            }
        } catch {
            check(false, "frameAck hello and frameShown routing: \(error)")
        }
        expectThrow("rejects a non-boolean frameAck") { _ = try hello(withFrameAck("1")) }
        expectThrow("rejects frameShown before hello") {
            var session = ReceiverSession.greeting
            _ = try session.receive(object(shown))
        }

        // The capture path: a new picture is held, and taken for encoding only
        // while the window has room; frames still encoding are `inFlight`.
        var window = FrameWindow<Int>(acknowledged: true)
        var sent: [(picture: Int, keyframe: Bool)] = []
        func offer(_ picture: Int?) {
            if let picture { window.hold(picture, inFlight: 0) }
            guard window.hasRoom(inFlight: 0), let next = window.take() else { return }
            window.sent(at: 0)
            sent.append(next)
        }
        offer(1)
        offer(2)
        for picture in 3...5 { offer(picture) }
        check(sent.map(\.picture) == [1, 2] && window.unshown == 2 && !window.hasRoom(inFlight: 0),
              "sends exactly two video messages, then nothing while neither is acknowledged")
        check(sent.map(\.keyframe) == [true, false], "the first video message is a keyframe")
        window.requestKeyframe()
        check(window.hold(6, inFlight: 0) && window.waiting == 6, "a newer picture replaces the waiting one while the window is full")
        do {
            try window.shown(at: 0)
            check(window.hasRoom(inFlight: 0) && !window.hasRoom(inFlight: 1),
                  "one frameShown opens one slot, and a frame still encoding fills it")
            offer(nil)
            check(sent.count == 3 && sent.last?.picture == 6, "the acknowledged slot sends the newest picture, not a stale one")
            check(sent.last?.keyframe == true, "a keyframe request made while the window was full rides with the next send")
            offer(nil)
            check(sent.count == 3 && !window.hasRoom(inFlight: 0), "each frameShown releases exactly one video message")
            try window.shown(at: 0)
            offer(7)
            check(sent.last?.picture == 7 && sent.last?.keyframe == false, "the carried keyframe request is spent once")
            try window.shown(at: 0)
            try window.shown(at: 0)
            check(window.unshown == 0, "one frameShown per video message balances the window")
        } catch {
            check(false, "frame window accounting: \(error)")
        }
        do {
            try window.shown(at: 0)
            check(false, "a frameShown with no unacknowledged video message is a protocol error")
        } catch {
            check("\(error)".contains("more frameShown messages than video frames"),
                  "a frameShown with no unacknowledged video message is a protocol error with its reason")
        }

        var unpacedWindow = FrameWindow<Int>(acknowledged: false)
        for picture in 1...5 {
            unpacedWindow.hold(picture, inFlight: 0)
            _ = unpacedWindow.take()
            unpacedWindow.sent(at: 0)
        }
        check(unpacedWindow.hasRoom(inFlight: 2) && unpacedWindow.unshown == 0,
              "without frameAck the window never holds video back (today's behaviour)")
        do {
            try unpacedWindow.shown(at: 0)
            check(false, "frameShown without frameAck is a protocol error")
        } catch {
            check("\(error)".contains("did not offer frameAck"), "frameShown without frameAck is a protocol error with its reason")
        }

        // Closed-loop window adaptation: opens from 2 to 3 when steady pipeline
        // residency exceeds one frame period (~32 ms at 60 Hz), caps at
        // maxFrameWindow (4), and immediately cuts back on queue buildup.
        var adapted = FrameWindow<Int>(acknowledged: true, fps: 60)
        do {
            adapted.sent(at: 1.010, admittedAt: 1.000)
            try adapted.shown(at: 1.032) // 32 ms pipeline delay -> needed = Int(32/16.67) + 2 = 3
            check(adapted.limit == 3 && adapted.hasRoom(inFlight: 2),
                  "adaptive FrameWindow opens to 3 when steady residency exceeds one frame period")
            // A delay spike > shortest + period (32 + 16.7 = 48.7 ms) immediately cuts back.
            adapted.sent(at: 1.050, admittedAt: 1.040)
            try adapted.shown(at: 1.100) // 60 ms pipeline delay -> cutback to 2
            check(adapted.limit == Wire.frameWindow,
                  "adaptive FrameWindow cuts back immediately when pipeline delay grows by >1 frame period")
            // Long receiver pause (> 1 s) does not distort the window.
            adapted.sent(at: 2.000, admittedAt: 2.000)
            try adapted.shown(at: 5.000)
            check(adapted.limit == Wire.frameWindow,
                  "adaptive FrameWindow ignores pause cutoffs (> 1 s)")
            // Very high steady residency caps cleanly at Wire.maxFrameWindow (4).
            var highDelay = FrameWindow<Int>(acknowledged: true, fps: 60)
            for step in 0..<5 {
                let t = 10.0 + Double(step) * 0.1
                highDelay.sent(at: t + 0.015, admittedAt: t)
                try highDelay.shown(at: t + 0.060) // 60 ms -> needed = 5, capped at 4
            }
            check(highDelay.limit == Wire.maxFrameWindow,
                  "adaptive FrameWindow caps at Wire.maxFrameWindow (4)")
        } catch {
            check(false, "adaptive frame window tests: \(error)")
        }
        frameStatsTests()
    }

    // Live numbers, computed only when a frameShown arrives. Times are exact
    // binary fractions so period boundaries are exact.
    static func frameStatsTests() {
        var window = FrameWindow<Int>(acknowledged: true)
        var lines: [(index: Int, stats: FrameStats)] = []
        do {
            // The first frameShown opens the period; pictures before it are not counted.
            window.hold(0, inFlight: 0)
            _ = window.take()
            window.sent(at: 0.5)
            check(try window.shown(at: 1.0) == nil, "the first frameShown starts a period and reports nothing")
            // One video message every 1/8 s, shown 1/64 s after it was handed to
            // the transport, except message 40 (1/16 s). Every fourth period
            // slot, a second picture is captured while the window is full.
            for index in 1...80 {
                let shownAt = 1.0 + Double(index) * 0.125
                let roundTrip = index == 40 ? 0.0625 : 0.015625
                window.hold(index, inFlight: 0)
                _ = window.take()
                window.sent(at: shownAt - roundTrip)
                if index % 4 == 0 { window.hold(1000 + index, inFlight: 1) }
                if let stats = try window.shown(at: shownAt) { lines.append((index, stats)) }
            }
        } catch {
            check(false, "frame stats accounting: \(error)")
        }
        check(lines.count == 1 && lines.first?.index == 80,
              "reports once, on the first frameShown at least 10 s after the period began")
        if let stats = lines.first?.stats {
            check(stats.fps == 8 && stats.roundTripMax == 0.0625
                  && abs(stats.roundTripAverage - (79 * 0.015625 + 0.0625) / 80) < 1e-12 && stats.windowFull == 0.2,
                  "shown rate, round trip from transport hand-off to frameShown, and window-full share of captured pictures")
            check(stats.line(receiver: "Desk A")
                  == "Receiver Desk A: shown 8.0 fps, frame round trip avg 16.2 ms (max 62.5), window full 20%",
                  "formats the live line as the contract states")
        }
        do {
            // Frames stop for longer than a period: the next frameShown starts a new
            // period instead of reporting numbers that span the pause.
            window.hold(2000, inFlight: 0)
            _ = window.take()
            window.sent(at: 30.0)
            check(try window.shown(at: 30.25) == nil, "a frameShown after a pause starts a new period")
            window.hold(2001, inFlight: 0)
            _ = window.take()
            window.sent(at: 31.0)
            check(try window.shown(at: 31.25) == nil && window.unshown == 0,
                  "the restarted period reports only after another 10 s")
        } catch {
            check(false, "frame stats after a pause: \(error)")
        }
        check(FrameStats.unavailableLine(receiver: "Old").contains("frame round-trip numbers are unavailable"),
              "says why a receiver without frameAck has no round-trip numbers")
    }

    static func rememberTests() {
        func object(_ json: String) throws -> [String: Any] { try Wire.object(Data(json.utf8)) }
        func rememberedJSON(host: String = grantHost, peer: String = grantPeer, psk: String = grantPSK,
                            name: String = #"Desk \"A\""#) -> String {
            #"{"type":"remembered","host":"\#(host)","peer":"\#(peer)","psk":"\#(psk)","name":"\#(name)"}"#
        }
        let remember = #"{"type":"remember"}"#
        let remembered = rememberedJSON()
        do {
            var session = ReceiverSession.greeting
            _ = try session.receive(object(#"{"type":"held","showing":""}"#))
            check(!session.send(.rememberName("Mac")), "sends remember-name only after the receiver asked")
            let asked = try session.receive(object(remember))
            check(asked == .remember && session == .remembering(showing: "", named: false),
                  "a held session-code connection accepts remember")
            let update = try session.receive(object(#"{"type":"held","showing":"Host B"}"#))
            check(update == .held(showing: "Host B") && session == .remembering(showing: "Host B", named: false),
                  "a held update keeps the pending remember")
            check(session.send(.request) && !session.send(.release), "request stays allowed while the receiver decides")
            check(session.send(.rememberName("Mac")) && !session.send(.rememberName("Mac")),
                  "sends remember-name exactly once")
            let stored = try session.receive(object(remembered))
            if case .remembered(let result) = stored {
                check(result.hostID == grantHost && result.peerID == grantPeer
                      && result.psk == Data(repeating: 0xff, count: 16) && result.name == "Desk \"A\""
                      && session == .held(showing: "Host B"),
                      "parses remembered and returns to held")
            } else {
                check(false, "parses remembered and returns to held")
            }
            var declined = ReceiverSession.held(showing: "")
            _ = try declined.receive(object(remember))
            _ = declined.send(.rememberName("Mac"))
            let panel = try hello(receiverHello)
            let start = try declined.receive(object(receiverHello))
            check(start == .start(panel) && declined.isActive, "hello after remember-name starts the session (declined or chosen)")
        } catch {
            check(false, "remember flow: \(error)")
        }
        expectThrow("rejects remember on a paired connection") {
            var state = ReceiverSession.held(showing: "")
            _ = try state.receive(object(remember), storedHostID: grantHost)
        }
        expectThrow("rejects remember before held") {
            var state = ReceiverSession.greeting
            _ = try state.receive(object(remember))
        }
        expectThrow("rejects remember with extra fields") {
            var state = ReceiverSession.held(showing: "")
            _ = try state.receive(object(#"{"type":"remember","name":"x"}"#))
        }
        expectThrow("rejects a second remember while one is pending") {
            var state = ReceiverSession.remembering(showing: "", named: true)
            _ = try state.receive(object(remember))
        }
        expectThrow("rejects remembered before remember-name") {
            var state = ReceiverSession.remembering(showing: "", named: false)
            _ = try state.receive(object(remembered))
        }
        expectThrow("rejects remembered without remember") {
            var state = ReceiverSession.held(showing: "")
            _ = try state.receive(object(remembered))
        }
        for (json, reason) in [(rememberedJSON(psk: "ffff"), "a short PSK"),
                               (rememberedJSON(psk: grantPSK.uppercased()), "an uppercase PSK"),
                               (rememberedJSON(peer: grantPeer.uppercased()), "an uppercase peer id"),
                               (rememberedJSON(peer: "0011"), "a short peer id"),
                               (rememberedJSON(host: "short"), "a short host id"),
                               (rememberedJSON(name: ""), "an empty name"),
                               (rememberedJSON(name: String(repeating: "n", count: 65)), "a 65-byte name")] {
            expectThrow("rejects remembered with \(reason)") {
                var state = ReceiverSession.remembering(showing: "", named: true)
                _ = try state.receive(object(json))
            }
        }
        expectThrow("rejects remembered with an extra field") {
            var state = ReceiverSession.remembering(showing: "", named: true)
            _ = try state.receive(object(remembered.replacingOccurrences(of: "{\"type\"", with: "{\"extra\":\"1\",\"type\"")))
        }
    }

    static func pairingDigitTests() {
        let expected = Array("12345678".utf8)
        for text in ["1234 5678", "12345678", " 1234 5678\n", "1234\t5678\r\n"] {
            check((try? PairingCode.pairingDigits(text)) == expected, "accepts the pairing code as \(text.debugDescription)")
        }
        for text in ["1234-5678", "1234567", "123456789", "abcd efgh", "", "\u{FF11}234 5678"] {
            expectThrow("refuses the pairing code \(text.debugDescription)") { _ = try PairingCode.pairingDigits(text) }
        }
    }

    static func nameTests() {
        check(Wire.localName("Studio Mac") == "Studio Mac", "keeps a printable ASCII computer name")
        check(Wire.localName("  Two   spaces  ") == "Two spaces", "collapses and trims spaces in the computer name")
        check(Wire.localName(nil) == "Mac" && Wire.localName("") == "Mac" && Wire.localName("\u{1F5A5}\u{FE0F}") == "Mac",
              "falls back to Mac when nothing printable is left")
        check(Wire.localName("Zo\u{EB}\u{2019}s MacBook") == "Zoe's MacBook", "transliterates accents and typographic quotes")
        check(Wire.localName(String(repeating: "a", count: 100)) == String(repeating: "a", count: 64),
              "limits the computer name to 64 bytes")
        check(Wire.localName("Tab\there") == "Tabhere", "drops control characters")
        check(Wire.wireName("Desk", allowEmpty: false) == "Desk" && Wire.wireName("", allowEmpty: false) == nil
              && Wire.wireName("", allowEmpty: true) == "" && Wire.wireName("Caf\u{E9}", allowEmpty: false) == nil
              && Wire.wireName(String(repeating: "n", count: 65), allowEmpty: false) == nil && Wire.wireName(7, allowEmpty: true) == nil,
              "accepts only 1-64 printable ASCII wire names")
    }

    static func pairingWireTests() {
        func hexData(_ text: String) -> Data { Wire.decodeHex(text) ?? Data() }
        func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
        // RFC 5869 A.1 (HKDF-SHA256): T(1) is the first 32 bytes of the 42-byte OKM.
        let rfc = PairingWire.deriveKey(secret: Data(repeating: 0x0b, count: 22), salt: Data(0...12),
                                        info: Data(0xf0...0xf9))
        check(bytes(rfc) == hexData("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"),
              "derives HKDF-SHA256 keys matching RFC 5869 A.1")
        let nonce = Data(0xf0...0xff)
        let nonceHex = "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"
        check(PairingWire.context(nonce: nonce) == Data("locachy-extdisplay-pair-v1".utf8) + nonce,
              "uses the label followed by the advertisement nonce as SPAKE2+ context")
        let shareP = Data([0x04] + [UInt8](repeating: 0x11, count: 64))
        do {
            let frame = try PairingWire.pairFrame(nonce: nonce, share: shareP)
            let text = #"{"type":"pair","n":"\#(nonceHex)","share":"04\#(String(repeating: "11", count: 64))"}"#
            check(frame == Data([0, 0, 0, UInt8(text.utf8.count)]) + Data(text.utf8),
                  "builds the pair frame in the documented key order with lowercase hex")
        } catch {
            check(false, "builds the pair frame: \(error)")
        }
        let shareV = String(repeating: "22", count: 65)
        let confirmV = String(repeating: "33", count: 32)
        let verify = #"{"type":"pair-verify","share":"\#(shareV)","confirm":"\#(confirmV)"}"#
        check((try? PairingWire.reply(Data(verify.utf8), shareSize: 65, confirmSize: 32))
              == .verify(share: Data(repeating: 0x22, count: 65), confirm: Data(repeating: 0x33, count: 32)),
              "parses pair-verify into shareV and confirmV")
        for (reason, failure) in [("closed", PairingFailure.windowClosed), ("stale", .windowClosed), ("busy", .busy)] {
            let refused = #"{"type":"pair-refused","reason":"\#(reason)"}"#
            check((try? PairingWire.reply(Data(refused.utf8), shareSize: 65, confirmSize: 32)) == .refused(failure),
                  "maps pair-refused \(reason) to \"\(failure)\"")
        }
        for (json, reason) in [
            (#"{"type":"pair-refused","reason":"limit"}"#, "an unknown refusal reason"),
            (verify.replacingOccurrences(of: shareV, with: String(shareV.dropLast(2))), "a short shareV"),
            (verify.replacingOccurrences(of: confirmV, with: String(repeating: "3A", count: 32)), "uppercase hex"),
            (verify.replacingOccurrences(of: "{\"type\"", with: "{\"x\":\"1\",\"type\""), "an extra field"),
            (#"{"type":"pair-done","box":"00"}"#, "pair-done before pair-confirm"),
        ] {
            expectThrow("rejects pair-verify with \(reason)") {
                _ = try PairingWire.reply(Data(json.utf8), shareSize: 65, confirmSize: 32)
            }
        }

        let secret = Data(1...32)
        let keys = PairingWire.keys(sharedSecret: secret, nonce: nonce)
        check(bytes(keys.c2s) != bytes(keys.s2c) && bytes(keys.c2s).count == 32,
              "derives distinct 32-byte keys for each direction")
        do {
            let frame = try PairingWire.confirmFrame(confirm: Data(repeating: 0x44, count: 32), name: "Studio \"Mac\"", key: keys.c2s)
            let object = try Wire.object(Data(frame.dropFirst(4)))
            let box = object["box"] as? String ?? ""
            let plain = Data(#"{"name":"Studio \"Mac\""}"#.utf8)
            check(object.count == 3 && object["type"] as? String == "pair-confirm"
                  && object["confirm"] as? String == String(repeating: "44", count: 32)
                  && box.utf8.count == (plain.count + 16) * 2,
                  "builds pair-confirm with confirmP and a sealed name box")
            check((try? PairingWire.open(box, key: keys.c2s, type: "pair-confirm")) == plain,
                  "opens the sealed name box with the c2s key and the frame type as AAD")
            let sealed = hexData(box)
            let manual = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: Data(count: 12)),
                                                  ciphertext: sealed.prefix(sealed.count - 16), tag: sealed.suffix(16))
            check((try? ChaChaPoly.open(manual, using: keys.c2s, authenticating: Data("pair-confirm".utf8))) == plain,
                  "seals with an all-zero nonce as hex(ciphertext || tag)")
            expectThrow("refuses the name box under the s2c key") { _ = try PairingWire.open(box, key: keys.s2c, type: "pair-confirm") }
            expectThrow("refuses the name box under another frame type") { _ = try PairingWire.open(box, key: keys.c2s, type: "pair-done") }
            let flipped = String(box.dropLast()) + (box.hasSuffix("0") ? "1" : "0")
            expectThrow("refuses a modified box") { _ = try PairingWire.open(flipped, key: keys.c2s, type: "pair-confirm") }
        } catch {
            check(false, "pair-confirm round trip: \(error)")
        }

        func done(_ inner: String, key: SymmetricKey) throws -> Data {
            Wire.compactJSON(["type": "pair-done", "box": try PairingWire.seal(Data(inner.utf8), key: key, type: "pair-done")])
        }
        let paired = #"{"result":"paired","host":"\#(grantHost)","peer":"\#(grantPeer)","psk":"\#(grantPSK)","name":"Desk"}"#
        do {
            if case .paired(let result)? = try? PairingWire.outcome(try done(paired, key: keys.s2c), key: keys.s2c) {
                check(result.hostID == grantHost && result.peerID == grantPeer && result.name == "Desk"
                      && result.psk == Data(repeating: 0xff, count: 16), "opens a paired result")
            } else {
                check(false, "opens a paired result")
            }
            check((try? PairingWire.outcome(try done(#"{"result":"declined"}"#, key: keys.s2c), key: keys.s2c)) == .declined,
                  "opens a declined result")
            let wrongKey = try done(paired, key: keys.c2s)
            expectThrow("refuses pair-done sealed with the c2s key") { _ = try PairingWire.outcome(wrongKey, key: keys.s2c) }
            let extra = try done(#"{"result":"declined","name":"x"}"#, key: keys.s2c)
            expectThrow("refuses a declined result with extra fields") { _ = try PairingWire.outcome(extra, key: keys.s2c) }
            let noHost = try done(paired.replacingOccurrences(of: grantHost, with: "short"), key: keys.s2c)
            expectThrow("refuses a paired result with an invalid host") { _ = try PairingWire.outcome(noHost, key: keys.s2c) }
        } catch {
            check(false, "pair-done fixtures: \(error)")
        }

        var reader = FrameReader(limit: PairingWire.maxFrame)
        expectThrow("refuses pairing frames above 1024 bytes") {
            try reader.feed(Data([0, 0, 4, 1]) + Data(repeating: 0x20, count: 1025)) { _ in }
        }
        check(PairingFailure.wrongCode.description == "The code did not match"
              && PairingFailure.refused(receiver: "Desk").description == "Desk refused the pairing"
              && PairingFailure.windowClosed.description == "The pairing window on the receiver closed"
              && PairingFailure.busy.description == "Another host is pairing; try again",
              "words pairing failures as the Mac shows them")
    }

    static func annexBTests() {
        let idr = Data([0x65, 0x88, 0x84])
        let slice = Data([0x41, 0x9a])
        var avcc = Data([0, 0, 0, 3]) + idr + Data([0, 0, 0, 2]) + slice
        let sets = [Data([0x67, 0x42]), Data([0x68, 0xce])]
        let expected = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xce]) + Data([0, 0, 0, 1]) + idr
            + Data([0, 0, 0, 1]) + slice
        let output = avcc.withUnsafeBytes { AnnexB.fromAVCC($0, parameterSets: sets) }
        check(output == expected, "converts AVCC to Annex-B with SPS/PPS on keyframes")

        // Contiguous CMBlockBuffer fast path.
        var contigBlock: CMBlockBuffer?
        let contigMem = UnsafeMutableRawPointer.allocate(byteCount: avcc.count, alignment: 1)
        defer { contigMem.deallocate() }
        avcc.copyBytes(to: contigMem.assumingMemoryBound(to: UInt8.self), count: avcc.count)
        let contigStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: contigMem, blockLength: avcc.count,
            blockAllocator: kCFAllocatorNull, customBlockSource: nil,
            offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &contigBlock)
        check(contigStatus == kCMBlockBufferNoErr && contigBlock != nil
              && CMBlockBufferIsRangeContiguous(contigBlock!, atOffset: 0, length: avcc.count)
              && AnnexB.fromBlockBuffer(contigBlock!, parameterSets: sets) == expected,
              "converts a contiguous CMBlockBuffer to intact Annex-B")

        // Non-contiguous 2-segment CMBlockBuffer splitting an AVCC NAL unit across two
        // separate heap allocations so reading past segment 0 would yield corrupt bytes.
        let bigNal = Data((0..<64).map { UInt8(($0 * 17 + 5) & 0xff) })
        let fullAvcc = Data([0, 0, 0, UInt8(bigNal.count)]) + bigNal + Data([0, 0, 0, 2]) + slice
        let fullExpected = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xce])
            + Data([0, 0, 0, 1]) + bigNal + Data([0, 0, 0, 1]) + slice
        let splitAt = 19
        let part1 = fullAvcc.prefix(splitAt)
        let part2 = fullAvcc.dropFirst(splitAt)
        let seg1 = UnsafeMutableRawPointer.allocate(byteCount: part1.count + 64, alignment: 1)
        let seg2 = UnsafeMutableRawPointer.allocate(byteCount: part2.count, alignment: 1)
        defer { seg1.deallocate(); seg2.deallocate() }
        memset(seg1, 0xee, part1.count + 64)
        part1.copyBytes(to: seg1.assumingMemoryBound(to: UInt8.self), count: part1.count)
        part2.copyBytes(to: seg2.assumingMemoryBound(to: UInt8.self), count: part2.count)
        var nonContigBlock: CMBlockBuffer?
        let s0 = CMBlockBufferCreateEmpty(
            allocator: kCFAllocatorDefault, capacity: 2, flags: 0, blockBufferOut: &nonContigBlock)
        let s1 = nonContigBlock.map {
            CMBlockBufferAppendMemoryBlock(
                $0, memoryBlock: seg1, length: part1.count, blockAllocator: kCFAllocatorNull,
                customBlockSource: nil, offsetToData: 0, dataLength: part1.count, flags: 0)
        } ?? kCMBlockBufferBadPointerParameterErr
        let s2 = nonContigBlock.map {
            CMBlockBufferAppendMemoryBlock(
                $0, memoryBlock: seg2, length: part2.count, blockAllocator: kCFAllocatorNull,
                customBlockSource: nil, offsetToData: 0, dataLength: part2.count, flags: 0)
        } ?? kCMBlockBufferBadPointerParameterErr
        let isContig = nonContigBlock.map {
            CMBlockBufferIsRangeContiguous($0, atOffset: 0, length: fullAvcc.count)
        } ?? true
        let nonContigOut = nonContigBlock.flatMap { AnnexB.fromBlockBuffer($0, parameterSets: sets) }
        check(s0 == kCMBlockBufferNoErr && s1 == kCMBlockBufferNoErr && s2 == kCMBlockBufferNoErr
              && !isContig && nonContigOut == fullExpected,
              "converts a non-contiguous 2-segment CMBlockBuffer split mid-NAL to intact Annex-B")

        avcc = Data([0, 0, 0, 9, 0x65])
        check(avcc.withUnsafeBytes { AnnexB.fromAVCC($0, parameterSets: []) } == nil,
              "rejects an AVCC length that runs past the sample")
    }

    // A modifier key's own press must show the modifier and its release must
    // clear it, whether the message reports the state before or after the event.
    static func modifierTransitionTests() {
        let recorder = Recorder()
        let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { recorder.posted.append($0) })
        func shiftKey(_ state: Int, modifiers: Int) throws {
            try input.handle(["type": "key", "device": 1, "code": 42, "keysym": 0xffe1,
                              "modifiers": modifiers, "locks": 0, "state": state, "mapping": "logical"])
        }
        do {
            try shiftKey(1, modifiers: 0)   // state before: nothing held; Shift goes down
            try shiftKey(0, modifiers: 1)   // state before: Shift held; Shift goes up
            check(recorder.posted.map { $0.flags.contains(.maskShift) } == [true, false],
                  "a Shift press shows Shift and its release clears it (state before the event)")
        } catch {
            check(false, "Shift transitions, state before: \(error)")
        }
        recorder.posted.removeAll()
        do {
            try shiftKey(1, modifiers: 1)   // state after: Shift now held
            try shiftKey(0, modifiers: 0)   // state after: Shift now released
            check(recorder.posted.map { $0.flags.contains(.maskShift) } == [true, false],
                  "a Shift press shows Shift and its release clears it (state after the event)")
        } catch {
            check(false, "Shift transitions, state after: \(error)")
        }
    }

    static func logicalKey(_ input: RemoteInput, _ code: Int, _ sym: Int, _ state: Int,
                           modifiers: Int = 0, locks: Int = 0) throws {
        try input.handle(["type": "key", "device": 1, "code": code, "keysym": sym,
                          "modifiers": modifiers, "locks": locks, "state": state, "mapping": "logical"])
    }

    static func modifierRepeatTests() {
        let recorder = Recorder()
        let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { recorder.posted.append($0) })
        do {
            try logicalKey(input, 125, 0xffeb, 1)
            try logicalKey(input, 125, 0xffeb, 2, modifiers: 8)
            try logicalKey(input, 125, 0xffeb, 0, modifiers: 8)
            check(recorder.posted.map { $0.type } == [.flagsChanged, .flagsChanged],
                  "a Command repeat posts no flagsChanged event")

            recorder.posted.removeAll()
            // A special key needs no layout Shift/Option, so those bits must
            // not survive from its initial press after the live state changes.
            try logicalKey(input, 14, 0xff08, 1, modifiers: 1 | 4 | 8)
            try logicalKey(input, 14, 0xff08, 2, modifiers: 2, locks: 1)
            try input.handle(["type": "pointer", "x": 0.5, "y": 0.5])
            let repeatEvent = recorder.posted.dropFirst().first
            let liveFlags: CGEventFlags = [.maskControl, .maskAlphaShift]
            let checkedFlags: CGEventFlags = [.maskShift, .maskAlternate, .maskCommand, .maskControl, .maskAlphaShift]
            check(repeatEvent?.type == .keyDown && repeatEvent?.getIntegerValueField(.keyboardEventAutorepeat) == 1
                  && repeatEvent?.flags.intersection(checkedFlags) == liveFlags,
                  "a repeated ordinary key uses current modifiers and locks, not press-time flags")
            check(recorder.posted.last?.type == .mouseMoved && recorder.posted.last?.flags.intersection(checkedFlags) == liveFlags,
                  "an ordinary key repeat also updates modifiers for later pointer events")
        } catch {
            check(false, "modifier repeats: \(error)")
        }
    }

    static func commandSideTests() {
        let recorder = Recorder()
        let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { recorder.posted.append($0) })
        let left: UInt64 = 0x08, right: UInt64 = 0x10, noncoalesced: UInt64 = 0x100
        func deviceFlags(_ event: CGEvent) -> UInt64 { event.flags.rawValue & (left | right | noncoalesced) }
        do {
            try logicalKey(input, 125, 0xffeb, 1)
            try logicalKey(input, 126, 0xffec, 1, modifiers: 8)
            try logicalKey(input, 125, 0xffeb, 0, modifiers: 8)
            try input.handle(["type": "pointer", "x": 0.5, "y": 0.5])
            try input.handle(["type": "button", "button": 272, "state": 1, "x": 0.5, "y": 0.5])
            try input.handle(["type": "scroll", "dx": 0, "dy": -15, "phase": 2, "source": 1])
            try logicalKey(input, 126, 0xffec, 0, modifiers: 8)
            let transitions = recorder.posted.filter { $0.type == .flagsChanged }
            check(transitions.map(deviceFlags) == [left | noncoalesced, left | right | noncoalesced,
                                                   right | noncoalesced, noncoalesced],
                  "Command press and release events carry the currently held left/right device bits")
            check(transitions.map { $0.flags.contains(.maskCommand) } == [true, true, true, false],
                  "releasing Left Command keeps Command set until Right Command is released")
            let pointerEvents = recorder.posted.filter { $0.type != .flagsChanged }
            check(pointerEvents.map { $0.type } == [.mouseMoved, .leftMouseDown, .scrollWheel]
                  && pointerEvents.allSatisfy { $0.flags.contains(.maskCommand) && deviceFlags($0) == (right | noncoalesced) },
                  "motion, button and scroll events retain the held Right Command flags")
        } catch {
            check(false, "Command sides: \(error)")
        }
    }

    final class FakeCapsLockAuthority: CapsLockAuthority {
        var state: Bool
        var setCalls: [Bool] = []
        init(_ initial: Bool = false) { state = initial }
        func currentState() -> Bool? { state }
        func setState(_ on: Bool) -> Bool {
            setCalls.append(on)
            state = on
            return true
        }
        func waitUntilConfirmed(_ desired: Bool) -> Bool { state == desired }
    }

    static func capsLockSyncTests() {
        let bounds = { CGRect(x: 0, y: 0, width: 1920, height: 1200) }
        let auth = FakeCapsLockAuthority(false)
        let fakeHid = FakeVirtualKeyboard(ready: true)
        let coord = InputCoordinator(live: false, virtualKeyboard: fakeHid, capsAuthority: auth)
        let recA = Recorder(), recB = Recorder()
        let inputA = RemoteInput(bounds: bounds, sink: { recA.posted.append($0) }, coordinator: coord, capsSyncNegotiated: true)
        let inputB = RemoteInput(bounds: bounds, sink: { recB.posted.append($0) }, coordinator: coord, capsSyncNegotiated: true)
        var updatesA: [Bool] = [], updatesB: [Bool] = []
        coord.registerCapsLockSubscriber(sessionID: inputA.sessionID) { updatesA.append($0) }
        coord.registerCapsLockSubscriber(sessionID: inputB.sessionID) { updatesB.append($0) }
        check(updatesA == [false] && updatesB == [false],
              "negotiated Caps Lock delivers initial Mac snapshot to each receiver")
        do {
            // Receiver A toggles Caps Lock: Mac authority flips and broadcasts to A and B.
            try inputA.handle(["type": "capsLockToggle"])
            check(auth.state == true && auth.setCalls == [true] && updatesA == [false, true] && updatesB == [false, true],
                  "capsLockToggle flips Mac authority and broadcasts to every subscribed receiver")
            // A stray receiver capsLockState must never overwrite Mac authority.
            try inputB.handle(["type": "capsLockState", "caps": false])
            check(auth.state == true && auth.setCalls == [true],
                  "receiver capsLockState is ignored; macOS remains sole authority")
            // Local change on Mac keyboard is broadcast by polling to all receivers.
            auth.state = false
            coord.pollCapsLockState()
            check(updatesA == [false, true, false] && updatesB == [false, true, false],
                  "local Mac Caps Lock change broadcasts to all receivers")
            // Physical Caps key (sym 0xffe5) is suppressed in negotiated mode without HID Caps injection.
            let hidCountBefore = fakeHid.keyboardReports.count
            try logicalKey(inputA, 58, 0xffe5, 1)
            check(fakeHid.keyboardReports.count == hidCountBefore && auth.state == false,
                  "physical Caps Lock key event is ignored when capsLock sync is negotiated")
            // Remapped evdev 58 -> Control_L must not inject HID Caps Lock (0x39).
            try logicalKey(inputA, 58, 0xffe3, 1)
            try logicalKey(inputA, 58, 0xffe3, 0)
            check(fakeHid.keyboardReports.count == hidCountBefore
                  && recA.posted.contains(where: { $0.type == .flagsChanged && $0.flags.contains(.maskControl) })
                  && !recA.posted.contains(where: { $0.getIntegerValueField(.keyboardEventKeycode) == 57 }),
                  "remapped evdev 58 (Control) bypasses HID Caps Lock and posts Control")
            // Fallback CGEvent path (no HID) reflects authoritative Mac Caps Lock even with stripped wire bits.
            let fbCoord = InputCoordinator(live: false, virtualKeyboard: nil, capsAuthority: auth)
            let fbRec = Recorder()
            let fbInput = RemoteInput(bounds: bounds, sink: { fbRec.posted.append($0) }, coordinator: fbCoord, capsSyncNegotiated: true)
            auth.state = true
            try logicalKey(fbInput, 30, 0x61, 1, modifiers: 0, locks: 0)
            try logicalKey(fbInput, 30, 0x61, 0, modifiers: 0, locks: 0)
            check(fbRec.posted.count == 2 && fbRec.posted.allSatisfy { $0.flags.contains(.maskAlphaShift) },
                  "fallback CGEvent keys reflect authoritative Mac Caps Lock when wire lock bits are stripped")
        } catch {
            check(false, "negotiated Caps Lock sync: \(error)")
        }
    }

    static func capsLockTests() {
        let recorder = Recorder()
        let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { recorder.posted.append($0) })
        do {
            try logicalKey(input, 58, 0xffe5, 1)
            try logicalKey(input, 58, 0xffe5, 2, locks: 1)
            try logicalKey(input, 58, 0xffe5, 0, locks: 1)
            try logicalKey(input, 58, 0xffe5, 1, locks: 1)
            try logicalKey(input, 58, 0xffe5, 2)
            try logicalKey(input, 58, 0xffe5, 0)
            check(recorder.posted.map { $0.type } == Array(repeating: .flagsChanged, count: 4)
                  && recorder.posted.map { $0.flags.contains(.maskAlphaShift) } == [true, true, false, false],
                  "Caps Lock toggles on press, stays unchanged on release and never repeats")
        } catch {
            check(false, "Caps Lock transitions: \(error)")
        }
    }

final class FakeVirtualKeyboard: VirtualKeyboardBackend {
    var status: HidHelperStatus
    var isReady: Bool { status.state == .ready }
    var keyboardReports: [(UInt8, [UInt16])] = []
    var consumerReports: [[UInt16]] = []
    var resets = 0
    var failSends = false

    init(ready: Bool = true) {
        status = HidHelperStatus(state: ready ? .ready : .unavailable, detail: 0)
    }

    func sendKeyboardReport(modifiers: UInt8, keys: [UInt16]) -> Bool {
        if failSends { return false }
        keyboardReports.append((modifiers, keys))
        return true
    }

    func sendConsumerReport(usages: [UInt16]) -> Bool {
        if failSends { return false }
        consumerReports.append(usages)
        return true
    }

    func reset() {
        resets += 1
    }

    func stop() {}
}

    static func physicalAndVirtualHidTests() {
        // 1. Physical 1:1 CGEvent fallback (no virtual keyboard): evdev maps directly
        // to macOS CGKeyCode, arrow/function keys include implicit SecondaryFn/NumericPad flags.
        do {
            let recorder = Recorder()
            let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                    sink: { recorder.posted.append($0) })
            try input.handle(["type": "key", "device": 1, "code": 125, "keysym": 0xffeb,
                              "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"])
            try input.handle(["type": "key", "device": 1, "code": 103, "keysym": 0xff52,
                              "modifiers": 8, "locks": 0, "state": 1, "mapping": "logical"])
            try input.handle(["type": "key", "device": 1, "code": 103, "keysym": 0xff52,
                              "modifiers": 8, "locks": 0, "state": 0, "mapping": "logical"])
            try input.handle(["type": "key", "device": 1, "code": 125, "keysym": 0xffeb,
                              "modifiers": 8, "locks": 0, "state": 0, "mapping": "logical"])
            check(recorder.posted.count == 4
                  && recorder.posted[0].type == .flagsChanged
                  && recorder.posted[0].getIntegerValueField(.keyboardEventKeycode) == 55
                  && recorder.posted[0].flags.contains(.maskCommand)
                  && recorder.posted[1].type == .keyDown
                  && recorder.posted[1].getIntegerValueField(.keyboardEventKeycode) == 126
                  && recorder.posted[1].flags.contains(.maskSecondaryFn)
                  && recorder.posted[1].flags.contains(.maskNumericPad)
                  && recorder.posted[3].type == .flagsChanged
                  && !recorder.posted[3].flags.contains(.maskCommand),
                  "physical 1:1 CGEvent fallback maps evdev Meta+Up with implicit SecondaryFn/NumericPad flags")
        } catch {
            check(false, "physical CGEvent fallback: \(error)")
        }

        // 2. Ready virtual HID backend receives raw USB HID reports for Meta hold + keys,
        // ignores Linux repeat events (macOS repeats natively), updates pointer modifier flags,
        // and resets on cancel.
        do {
            let recorder = Recorder()
            let fakeHid = FakeVirtualKeyboard(ready: true)
            let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                    sink: { recorder.posted.append($0) },
                                    virtualKeyboard: fakeHid)
            // Press Left Meta (evdev 125 -> HID modifier 0x08)
            try input.handle(["type": "key", "device": 1, "code": 125, "keysym": 0xffeb,
                              "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"])
            // Press C (evdev 46 -> HID usage 0x06), repeat, then release C
            try input.handle(["type": "key", "device": 1, "code": 46, "keysym": 0x63,
                              "modifiers": 8, "locks": 0, "state": 1, "mapping": "logical"])
            try input.handle(["type": "key", "device": 1, "code": 46, "keysym": 0x63,
                              "modifiers": 8, "locks": 0, "state": 2, "mapping": "logical"])
            // Pointer click while Meta held in virtual HID must carry Command flag on CGEvent
            try input.handle(["type": "button", "button": 272, "state": 1, "x": 0.5, "y": 0.5])
            try input.handle(["type": "button", "button": 272, "state": 0, "x": 0.5, "y": 0.5])
            try input.handle(["type": "key", "device": 1, "code": 46, "keysym": 0x63,
                              "modifiers": 8, "locks": 0, "state": 0, "mapping": "logical"])
            // Cancel while Meta still held must reset virtual HID
            try input.handle(["type": "cancel", "scope": "all"])
            check(fakeHid.keyboardReports.count == 3
                  && fakeHid.keyboardReports[0].0 == 0x08 && fakeHid.keyboardReports[0].1 == []
                  && fakeHid.keyboardReports[1].0 == 0x08 && fakeHid.keyboardReports[1].1 == [0x06]
                  && fakeHid.keyboardReports[2].0 == 0x08 && fakeHid.keyboardReports[2].1 == []
                  && fakeHid.resets == 1
                  && recorder.posted.count == 2
                  && recorder.posted[0].type == .leftMouseDown
                  && recorder.posted[0].flags.contains(.maskCommand)
                  && input.heldCount == 0,
                  "virtual HID backend receives raw modifier+key reports, suppresses repeat, syncs mouse flags, and resets on cancel")
        } catch {
            check(false, "virtual HID backend: \(error)")
        }

        // 3. When virtual HID send fails mid-session, RemoteInput cleanly falls back to CGEvent.
        do {
            let recorder = Recorder()
            let fakeHid = FakeVirtualKeyboard(ready: true)
            fakeHid.failSends = true
            let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                    sink: { recorder.posted.append($0) },
                                    virtualKeyboard: fakeHid)
            try input.handle(["type": "key", "device": 1, "code": 30, "keysym": 0x61,
                              "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"])
            try input.handle(["type": "key", "device": 1, "code": 30, "keysym": 0x61,
                              "modifiers": 0, "locks": 0, "state": 0, "mapping": "logical"])
            check(recorder.posted.count == 2
                  && recorder.posted[0].type == .keyDown
                  && recorder.posted[0].getIntegerValueField(.keyboardEventKeycode) == 0
                  && recorder.posted[1].type == .keyUp
                  && fakeHid.resets >= 1,
                  "virtual HID write failure falls back transparently to physical CGEvent")
        } catch {
            check(false, "virtual HID fallback on failure: \(error)")
        }

        // 4. JIS, Menu, Wakeup, and Brightness keymap additions.
        check(KeyMap.hidKey(forEvdev: 85) == .keyboard(0x35) && KeyMap.macKeyCode(forEvdev: 85) == 50,
              "KeyMap maps JIS Zenkaku/Hankaku (85) to HID 0x35 and macOS keycode 50")
        check(KeyMap.hidKey(forEvdev: 90) == .keyboard(0x88) && KeyMap.macKeyCode(forEvdev: 90) == 104
              && KeyMap.hidKey(forEvdev: 91) == .keyboard(0x88) && KeyMap.macKeyCode(forEvdev: 91) == 104,
              "KeyMap maps JIS Katakana (90) and Hiragana (91) to HID 0x88 and macOS Kana 104")
        check(KeyMap.hidKey(forEvdev: 139) == .keyboard(0x65) && KeyMap.macKeyCode(forEvdev: 139) == 110
              && KeyMap.macKeyCode(forEvdev: 143) == 63,
              "KeyMap maps Menu (139) and Wakeup (143)")
        check(KeyMap.hidKey(forEvdev: 224) == .consumer(0x70) && KeyMap.hidKey(forEvdev: 225) == .consumer(0x6F),
              "KeyMap maps BrightnessDown (224) and BrightnessUp (225) to USB HID consumer usages")
        do {
            let recorder = Recorder()
            let fakeHid = FakeVirtualKeyboard(ready: true)
            let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                    sink: { recorder.posted.append($0) },
                                    virtualKeyboard: fakeHid)
            try input.handle(["type": "key", "device": 1, "code": 225, "keysym": 0,
                              "modifiers": 0, "locks": 0, "state": 1, "mapping": "physical"])
            try input.handle(["type": "key", "device": 1, "code": 225, "keysym": 0,
                              "modifiers": 0, "locks": 0, "state": 0, "mapping": "physical"])
            check(fakeHid.consumerReports == [[0x6F], []],
                  "BrightnessUp sends consumer usage 0x6F press and release through virtual HID")
        } catch {
            check(false, "Brightness consumer report: \(error)")
        }
    }

    static func tabletAndTouchTests() {
        let negRect = CGRect(x: -1920, y: 120, width: 1920, height: 1080)
        var clock: TimeInterval = 100.0
        let recorder = Recorder()
        let input = RemoteInput(bounds: { negRect }, now: { clock }, sink: { recorder.posted.append($0) })
        do {
            // Active stylus proximity (pen) -> tip down -> axis (pressure + tilt) -> tip up -> eraser switch -> barrel -> cancel
            try input.handle(["type": "tablet", "event": "proximity", "in": true, "tool": "pen",
                              "id": 12345, "caps": 7, "x": 0.5, "y": 0.25])
            check(recorder.posted.count == 2 && recorder.posted[0].type == .tabletProximity
                  && recorder.posted[0].getIntegerValueField(.tabletProximityEventPointerType) == 1
                  && recorder.posted[0].getIntegerValueField(.tabletProximityEventEnterProximity) == 1
                  && (recorder.posted[0].getIntegerValueField(.tabletProximityEventCapabilityMask) & 0x0580) == 0x0580
                  && abs(recorder.posted[1].location.x - (-960.0)) < 0.01
                  && abs(recorder.posted[1].location.y - 390.0) < 0.01,
                  "tablet proximity maps strictly into negative-origin virtual display with Quartz capability mask")

            recorder.posted.removeAll()
            try input.handle(["type": "tablet", "event": "tip", "down": true, "x": 0.5, "y": 0.25, "pressure": 0.25, "buttons": 1])
            try input.handle(["type": "tablet", "event": "axis", "x": 0.501, "y": 0.252, "pressure": 0.65,
                              "tiltX": 30.0, "tiltY": -15.0, "distance": 0.0, "rotation": 0.0, "buttons": 1])
            try input.handle(["type": "tablet", "event": "tip", "down": false, "x": 0.501, "y": 0.252, "pressure": 0.0, "buttons": 0])
            check(recorder.posted.count == 3
                  && recorder.posted[0].type == .leftMouseDown
                  && recorder.posted[1].type == .leftMouseDragged
                  && recorder.posted[2].type == .leftMouseUp
                  && abs(recorder.posted[1].getDoubleValueField(.mouseEventPressure) - 0.65) < 0.02
                  && abs(recorder.posted[1].getDoubleValueField(.tabletEventPointPressure) - 0.65) < 0.02
                  && abs(recorder.posted[1].getDoubleValueField(.tabletEventTiltX) - 0.5) < 0.02
                  && abs(recorder.posted[1].getDoubleValueField(.tabletEventTiltY) - (-0.25)) < 0.02
                  && recorder.posted[1].getIntegerValueField(.mouseEventSubtype) == Int64(CGEventMouseSubtype.tabletPoint.rawValue),
                  "tablet stroke sets BOTH mouseEventPressure and tabletEventPointPressure plus tilt and tabletPoint subtype")

            recorder.posted.removeAll()
            try input.handle(["type": "tablet", "event": "proximity", "in": true, "tool": "eraser",
                              "id": 999, "caps": 1, "x": 0.25, "y": 0.5])
            check(recorder.posted.count == 3
                  && recorder.posted[0].type == .tabletProximity
                  && recorder.posted[0].getIntegerValueField(.tabletProximityEventEnterProximity) == 0
                  && recorder.posted[1].type == .tabletProximity
                  && recorder.posted[1].getIntegerValueField(.tabletProximityEventPointerType) == 3
                  && recorder.posted[1].getIntegerValueField(.tabletProximityEventEnterProximity) == 1,
                  "switching pen to eraser emits proximity-out then eraser proximity-in")

            recorder.posted.removeAll()
            try input.handle(["type": "tablet", "event": "button", "button": 331, "state": 1, "x": 0.25, "y": 0.5, "buttons": 2])
            try input.handle(["type": "tablet", "event": "button", "button": 331, "state": 0, "x": 0.25, "y": 0.5, "buttons": 0])
            try input.handle(["type": "cancel", "scope": "all"])
            check(recorder.posted.count == 3
                  && recorder.posted[0].type == .rightMouseDown
                  && recorder.posted[1].type == .rightMouseUp
                  && recorder.posted[2].type == .tabletProximity
                  && recorder.posted[2].getIntegerValueField(.tabletProximityEventEnterProximity) == 0,
                  "stylus lower barrel maps to right-click and cancel emits proximity-out")

            // Multi-touch: 1-finger tap at exact display coordinates
            recorder.posted.removeAll()
            clock = 200.0
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "down", "x": 0.5, "y": 0.5, "xmm": 150.0, "ymm": 90.0]]])
            clock = 200.08
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "up", "x": 0.5, "y": 0.5, "xmm": 150.5, "ymm": 90.2]]])
            check(recorder.posted.count == 2 && recorder.posted[0].type == .leftMouseDown && recorder.posted[1].type == .leftMouseUp
                  && abs(recorder.posted[0].location.x - (-960.0)) < 0.01 && abs(recorder.posted[0].location.y - 660.0) < 0.01,
                  "1-finger tap clicks at exact virtual display coordinates")

            // Multi-touch: 1-finger long-press -> right click, lift does nothing
            recorder.posted.removeAll()
            clock = 210.0
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "down", "x": 0.25, "y": 0.25, "xmm": 75.0, "ymm": 45.0]]])
            clock = 210.6
            input.tickLongPress()
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "up", "x": 0.25, "y": 0.25, "xmm": 75.0, "ymm": 45.0]]])
            check(recorder.posted.count == 2 && recorder.posted[0].type == .rightMouseDown && recorder.posted[1].type == .rightMouseUp,
                  "1-finger long-press emits right-click and ignores lift")

            // Multi-touch: 1-finger drag -> leftMouseDown, leftMouseDragged, leftMouseUp
            recorder.posted.removeAll()
            clock = 220.0
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "down", "x": 0.2, "y": 0.2, "xmm": 60.0, "ymm": 40.0]]])
            clock = 220.05
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "move", "x": 0.3, "y": 0.2, "xmm": 90.0, "ymm": 40.0]]])
            clock = 220.1
            try input.handle(["type": "touch", "phase": "frame", "points": [["id": 0, "state": "up", "x": 0.3, "y": 0.2, "xmm": 90.0, "ymm": 40.0]]])
            check(recorder.posted.map { $0.type } == [.leftMouseDown, .leftMouseDragged, .leftMouseUp],
                  "1-finger drag emits left mouse down, dragged, and up")

            // Multi-touch: 2-finger smooth scroll sets event.location inside virtual display
            recorder.posted.removeAll()
            clock = 230.0
            try input.handle(["type": "touch", "phase": "frame", "points": [
                ["id": 0, "state": "down", "x": 0.4, "y": 0.5, "xmm": 120.0, "ymm": 90.0],
                ["id": 1, "state": "down", "x": 0.6, "y": 0.5, "xmm": 180.0, "ymm": 90.0]
            ]])
            clock = 230.05
            try input.handle(["type": "touch", "phase": "frame", "points": [
                ["id": 0, "state": "move", "x": 0.4, "y": 0.4, "xmm": 120.0, "ymm": 72.0],
                ["id": 1, "state": "move", "x": 0.6, "y": 0.4, "xmm": 180.0, "ymm": 72.0]
            ]])
            clock = 230.1
            try input.handle(["type": "touch", "phase": "frame", "points": [
                ["id": 0, "state": "up", "x": 0.4, "y": 0.4, "xmm": 120.0, "ymm": 72.0],
                ["id": 1, "state": "up", "x": 0.6, "y": 0.4, "xmm": 180.0, "ymm": 72.0]
            ]])
            let scrolls = recorder.posted.filter { $0.type == .scrollWheel }
            check(scrolls.count == 3
                  && scrolls.map { $0.getIntegerValueField(.scrollWheelEventScrollPhase) } == [1, 2, 4]
                  && scrolls.allSatisfy { negRect.contains($0.location) },
                  "2-finger scroll emits began/changed/ended anchored inside virtual display bounds")

            // Multi-touch: 2-finger pinch emits Command+ zoom step
            recorder.posted.removeAll()
            clock = 240.0
            try input.handle(["type": "touch", "phase": "frame", "points": [
                ["id": 0, "state": "down", "x": 0.45, "y": 0.5, "xmm": 135.0, "ymm": 90.0],
                ["id": 1, "state": "down", "x": 0.55, "y": 0.5, "xmm": 165.0, "ymm": 90.0]
            ]])
            clock = 240.05
            try input.handle(["type": "touch", "phase": "frame", "points": [
                ["id": 0, "state": "move", "x": 0.40, "y": 0.5, "xmm": 120.0, "ymm": 90.0],
                ["id": 1, "state": "move", "x": 0.60, "y": 0.5, "xmm": 180.0, "ymm": 90.0]
            ]])
            try input.handle(["type": "touch", "phase": "frame", "points": [
                ["id": 0, "state": "up", "x": 0.40, "y": 0.5, "xmm": 120.0, "ymm": 90.0],
                ["id": 1, "state": "up", "x": 0.60, "y": 0.5, "xmm": 180.0, "ymm": 90.0]
            ]])
            let zooms = recorder.posted.filter { $0.type == .keyDown && $0.flags.contains(.maskCommand) }
            check(!zooms.isEmpty && zooms.allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 24 },
                  "2-finger pinch outward emits Command+ zoom steps")
        } catch {
            check(false, "tablet and multi-touch tests: \(error)")
        }
    }

    // Scroll semantics as the receiver sends them: wheel steps are phase-2
    // updates with source 1 and no gesture phase; trackpad gestures bracket
    // with begin/update/end.
    static func scrollSemanticTests() {
        let recorder = Recorder()
        let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { recorder.posted.append($0) })
        do {
            try input.handle(["type": "scroll", "dx": 0, "dy": -15, "phase": 2, "source": 1])
            let wheel = recorder.posted.last!
            check(wheel.getIntegerValueField(.scrollWheelEventIsContinuous) == 0
                  && wheel.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
                  "a wheel step is a discrete event with no gesture phase")
        } catch {
            check(false, "wheel step: \(error)")
        }
        recorder.posted.removeAll()
        do {
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 1, "source": 2])
            try input.handle(["type": "scroll", "dx": 0, "dy": -4, "phase": 2, "source": 2])
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 3, "source": 2])
            let phases = recorder.posted.map { $0.getIntegerValueField(.scrollWheelEventScrollPhase) }
            let continuous = recorder.posted.map { $0.getIntegerValueField(.scrollWheelEventIsContinuous) }
            check(phases == [1, 2, 4] && continuous == [1, 1, 1],
                  "a trackpad gesture maps to began, changed, ended and stays continuous")
        } catch {
            check(false, "trackpad gesture: \(error)")
        }
        expectThrow("a wheel step cannot begin a gesture") {
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 1, "source": 1])
        }
    }

    final class GestureFixture {
        let input: RemoteInput
        let hid: Recorder, session: Recorder

        init() {
            // Set the observer independently of Quartz fields: macOS 27 carries
            // phases and progress in an attached IOHIDEvent, not legacy fields.
            let hid = Recorder(), session = Recorder(), report = DockReports()
            self.hid = hid
            self.session = session
            self.report = report
            input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { hid.posted.append($0) },
                                keyboardSink: { session.posted.append($0) },
                                observeDockSwipe: { report.events.append($0) })
        }

        private final class DockReports { var events: [DockSwipeEvent] = [] }
        private let report: DockReports
        var dockSamples: [DockSwipeEvent] { report.events }

        func send(_ json: String, scale: Double = 1) throws {
            try input.handle(Wire.object(Data(json.utf8)), scrollScale: scale)
        }

        func pinch(_ fingers: Int, _ phase: Int, scale: Double = 1, angle: Double = 0) throws {
            try send(#"{"type":"gesture","kind":"pinch","fingers":\#(fingers),"phase":\#(phase),"scale":\#(scale),"angle":\#(angle),"dx":0.0,"dy":0.0}"#)
        }

        func swipe(_ fingers: Int, _ phase: Int, dx: Double = 0, dy: Double = 0) throws {
            try send(#"{"type":"gesture","kind":"swipe","fingers":\#(fingers),"phase":\#(phase),"dx":\#(dx),"dy":\#(dy)}"#)
        }

        func scroll(_ phase: Int, dx: Double = 0, dy: Double = 0, edge: String? = nil, scale: Double = 1) throws {
            let suffix = edge.map { #", "edge":"\#($0)""# } ?? ""
            try send(#"{"type":"scroll","phase":\#(phase),"source":2,"dx":\#(dx),"dy":\#(dy)\#(suffix)}"#, scale: scale)
        }

        func tap(_ fingers: Int, _ count: Int) throws {
            try send(#"{"type":"gesture","kind":"tap","fingers":\#(fingers),"count":\#(count)}"#)
        }

        func clear() { hid.posted.removeAll(); session.posted.removeAll(); report.events.removeAll() }
    }

    static func trackpadPinchTests() {
        let f = GestureFixture()
        let subtype = CGEventField(rawValue: 110)!, phase = CGEventField(rawValue: 132)!
        let magnification = CGEventField(rawValue: 113)!, rotation = CGEventField(rawValue: 114)!
        do {
            try f.pinch(2, 1)
            try f.pinch(2, 2, scale: 1.02, angle: 1)
            check(f.hid.posted.isEmpty, "pinch zoom and rotation both wait for their deadzones")
            try f.pinch(2, 2, scale: 1.10, angle: 2.5)
            try f.pinch(2, 2, scale: 1.21, angle: -2)
            try f.pinch(2, 2, scale: 1.21)
            try f.pinch(2, 3, scale: 1.21)
            let zoom = f.hid.posted.filter { $0.getIntegerValueField(subtype) == 8 }
            let rotate = f.hid.posted.filter { $0.getIntegerValueField(subtype) == 5 }
            check(f.session.posted.isEmpty && f.hid.posted.count == 8 && f.hid.posted.allSatisfy { $0.type.rawValue == 29 },
                  "pinch posts simultaneous native zoom and rotation at the HID tap")
            let zoomDeltas = zoom.map { $0.getDoubleValueField(magnification) }
            check(zoom.map { $0.getIntegerValueField(phase) } == [1, 2, 2, 4]
                  && zoomDeltas.count == 4 && zoomDeltas[0] == 0 && zoomDeltas[3] == 0
                  && abs(zoomDeltas[1] - 0.10) < 1e-6 && abs(zoomDeltas[2] - (1.21 / 1.10 - 1)) < 1e-6,
                  "pinch magnification uses successive scale ratios and skips repeated values")
            check(rotate.map { $0.getIntegerValueField(phase) } == [1, 2, 2, 4]
                  && rotate.map { $0.getDoubleValueField(rotation) } == [0, -3.5, 2, 0],
                  "rotation negates clockwise wire angles and emits the accumulated deadzone before per-frame deltas")
            f.clear()
            for release in [4, 0] {
                try f.pinch(2, 1)
                try f.pinch(2, 2, scale: 0.90, angle: 5)
                f.clear()
                if release == 4 { try f.pinch(2, 4, scale: 0.90) }
                else { try f.send(#"{"type":"cancel","scope":"all"}"#) }
                check(f.hid.posted.map { $0.getIntegerValueField(phase) } == [8, 8],
                      "cancel \(release) ends both open pinch channels")
                f.clear()
                f.input.cancel()
                try f.pinch(2, 2, scale: 1.5, angle: 12)
                check(f.hid.posted.isEmpty, "cancel clears pinch state until another begin")
            }
            try f.pinch(3, 1)
            try f.pinch(3, 2, scale: 1.2, angle: 5)
            try f.pinch(3, 3, scale: 1.2)
            check(f.hid.posted.isEmpty && f.session.posted.isEmpty, "three-finger pinch is a validated no-op")
        } catch { check(false, "trackpad pinch: \(error)") }
    }

    static func dockSwipeTests() {
        let f = GestureFixture()
        do {
            try f.swipe(3, 1)
            try f.swipe(3, 2, dx: -12)
            check(f.dockSamples.isEmpty, "swipe does not activate below two millimeters")
            try f.swipe(3, 2, dx: -13, dy: 2)
            try f.swipe(3, 2, dx: -50, dy: 150)
            try f.swipe(3, 3)
            check(f.dockSamples.map(\.motion) == [.horizontal, .horizontal, .horizontal, .horizontal]
                  && f.dockSamples.map(\.phase) == [.began, .changed, .changed, .ended]
                  && f.dockSamples.map(\.progress) == [0, 0.05, 0.15, 0.15]
                  && f.dockSamples.last?.velocity == 8,
                  "left swipe advances Spaces, holds its initial axis, and caps exit velocity")
            let primary = f.session.posted.filter { $0.type.rawValue == 30 }
            check(primary.count == 4 && f.hid.posted.isEmpty,
                  "native DockSwipe CGEvents reach the session sink even without live input")
            // The native encoding has only type 30; legacy also has type 29.
            if f.session.posted.count == 8 {
                let legacyPhase = CGEventField(rawValue: 132)!, progress = CGEventField(rawValue: 124)!
                check(f.session.posted.map { $0.type.rawValue } == [30, 29, 30, 29, 30, 29, 30, 29]
                      && primary.map { $0.getIntegerValueField(legacyPhase) } == [1, 2, 2, 4]
                      && abs((primary.last?.getDoubleValueField(progress) ?? 0) - 0.15) < 1e-6,
                      "legacy DockSwipe encodes phase and progress and posts its companion event")
            } else {
                check(f.session.posted.count == 4, "native DockSwipe needs no companion event")
            }
            f.clear()
            try f.swipe(4, 1)
            try f.swipe(4, 2, dx: 2, dy: 100)
            f.input.cancel()
            f.input.cancel()
            check(f.dockSamples.map(\.motion) == [.vertical, .vertical, .vertical]
                  && f.dockSamples.map(\.phase) == [.began, .changed, .cancelled]
                  && f.dockSamples.map(\.progress) == [0, -0.2, -0.2],
                  "downward four-finger swipe targets App Exposé and focus loss cancels once")
            f.clear()
            try f.swipe(4, 1)
            try f.swipe(4, 2, dy: -100)
            try f.swipe(4, 2, dy: 25)
            try f.swipe(4, 3)
            check(f.dockSamples.map(\.progress) == [0, 0.2, 0.15, 0.15]
                  && f.dockSamples.last?.phase == .cancelled && (f.dockSamples.last?.velocity ?? 0) < 0,
                  "upward swipe advances Mission Control and retreat cancels near the origin")
            f.clear()
            try f.swipe(5, 1)
            try f.swipe(5, 2, dy: -180)
            try f.swipe(5, 4)
            check(f.session.posted.isEmpty, "five-finger swipe is a validated no-op")

            for (fingers, scale, release) in [(4, 2.0, 3), (5, 0.5, 0)] {
                f.clear()
                try f.pinch(fingers, 1)
                try f.pinch(fingers, 2, scale: 1.03)
                check(f.session.posted.isEmpty, "resting \(fingers)-finger pinch does not start a DockSwipe")
                try f.pinch(fingers, 2, scale: scale)
                if release == 0 { f.input.cancel() }
                else { try f.pinch(fingers, release, scale: scale) }
                let progress = scale > 1 ? 1.2 : -1.2
                check(f.dockSamples.map(\.progress) == [0, progress, progress]
                      && f.dockSamples.allSatisfy { $0.motion == .scale && $0.flavor == 3 }
                      && f.dockSamples.map(\.phase) == [.began, .changed, release == 0 ? .cancelled : .ended],
                      "\(fingers)-finger pinch sends Dock scale with the expected Desktop/Apps direction and terminal phase")
            }
        } catch { check(false, "DockSwipe translation: \(error)") }
    }

    static func edgeScrollTests() {
        let f = GestureFixture()
        do {
            try f.scroll(1, edge: "right", scale: 0.5)
            try f.scroll(2, dx: 16, scale: 0.5)
            check(f.hid.posted.isEmpty && f.session.posted.isEmpty, "right-edge scroll buffers the initial small movement in points")
            try f.scroll(2, dx: 14, scale: 0.5)
            try f.scroll(2, dx: 30, dy: -1, scale: 0.5)
            try f.scroll(3, scale: 0.5)
            check(f.dockSamples.map(\.phase) == [.began, .changed, .changed, .ended]
                  && f.dockSamples.map(\.progress) == [0, 0.05, 0.10, 0.10]
                  && f.dockSamples.allSatisfy { $0.motion == .fromRightEdge && $0.flavor == 1 }
                  && f.hid.posted.isEmpty,
                  "positive wire X from the right edge opens Notification Center without posting scroll events")
            for wireCancel in [true, false] {
                f.clear()
                try f.scroll(1, edge: "right")
                try f.scroll(2, dx: 50)
                if wireCancel { try f.scroll(4) } else { f.input.cancel() }
                check(f.dockSamples.map(\.phase) == [.began, .changed, .cancelled] && f.hid.posted.isEmpty,
                      "right-edge swipe cancels \(wireCancel ? "from the wire" : "on focus loss")")
            }
            for (dx, dy) in [(2.0, -15.0), (-15.0, -2.0), (9.0, 9.0)] {
                f.clear()
                try f.scroll(1, edge: "right")
                try f.scroll(2, dx: dx / 2, dy: dy / 2)
                try f.scroll(2, dx: dx / 2, dy: dy / 2)
                try f.scroll(3)
                let scroll = f.hid.posted
                check(f.session.posted.isEmpty && scroll.map { $0.type } == [.scrollWheel, .scrollWheel, .scrollWheel]
                      && scroll.map { $0.getIntegerValueField(.scrollWheelEventScrollPhase) } == [1, 2, 4]
                      && scroll.count == 3 && scroll[1].getDoubleValueField(.scrollWheelEventPointDeltaAxis1) == dy
                      && scroll[1].getDoubleValueField(.scrollWheelEventPointDeltaAxis2) == dx,
                      "edge motion (\(dx), \(dy)) falls back to ordinary scroll with the buffered displacement")
            }
            f.clear()
            for end in [3, 4, 0] {
                try f.scroll(1, edge: "right")
                try f.scroll(2, dx: 0.5, dy: -4)
                if end == 0 { f.input.cancel() } else { try f.scroll(end) }
            }
            check(f.session.posted.isEmpty && f.hid.posted.isEmpty, "tiny right-edge movement ends without orphan events")
            for edge in ["left", "top", "bottom"] {
                try f.scroll(1, edge: edge)
                try f.scroll(3)
            }
            check(f.hid.posted.map { $0.getIntegerValueField(.scrollWheelEventScrollPhase) } == [1, 4, 1, 4, 1, 4],
                  "the other three valid edges still pass through as ordinary scrolling")
        } catch { check(false, "right-edge scroll: \(error)") }
    }

    static func gestureTapAndValidationTests() {
        let f = GestureFixture()
        do {
            try f.send(#"{"type":"pointer","x":0.25,"y":0.5}"#)
            let point = f.hid.posted.last?.location
            f.clear()
            try f.tap(2, 1)
            check(point != nil && f.hid.posted.map { $0.type } == [.rightMouseDown, .rightMouseUp]
                  && f.hid.posted.allSatisfy { $0.location == point },
                  "two-finger tap right-clicks at the current cursor position")
            f.clear()
            try f.tap(2, 2)
            check(f.hid.posted.count == 1 && f.hid.posted.first?.type.rawValue == 29
                  && f.hid.posted.first?.getIntegerValueField(CGEventField(rawValue: 110)!) == 22,
                  "two-finger double tap emits native Smart Zoom at the HID tap")
            try logicalKey(f.input, 42, 0xffe1, 1)
            f.clear()
            try f.tap(3, 1)
            let required: CGEventFlags = [.maskControl, .maskCommand, .maskShift]
            check(f.hid.posted.isEmpty && f.session.posted.map { $0.type } == [.keyDown, .keyUp]
                  && f.session.posted.allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 2 && $0.flags.contains(required) },
                  "three-finger tap invokes Control-Command-D without clearing held Shift")
            try f.send(#"{"type":"pointer","x":0.25,"y":0.5}"#)
            check(f.hid.posted.last?.flags.intersection(required) == .maskShift && f.input.heldCount == 1,
                  "Look Up does not leave its temporary modifiers in session state")
            try logicalKey(f.input, 42, 0xffe1, 0, modifiers: 1)
            f.clear()
            for (fingers, count) in [(2, 3), (3, 2), (4, 1), (5, 1)] { try f.tap(fingers, count) }
            for phase in [1, 3, 4] {
                try f.send(#"{"type":"gesture","kind":"hold","fingers":1,"phase":\#(phase)}"#)
            }
            for state in [0, 1] {
                try f.send(#"{"type":"gesture","kind":"press","fingers":5,"state":\#(state)}"#)
            }
            check(f.hid.posted.isEmpty && f.session.posted.isEmpty, "unmapped taps, holds, and presses validate without posting")
        } catch { check(false, "trackpad tap/hold/press: \(error)") }

        let invalid = [
            #"{"type":"gesture","kind":"unknown","fingers":3,"phase":1}"#,
            #"{"type":"gesture","kind":true}"#,
            #"{"type":"gesture","kind":"hold","fingers":0,"phase":1}"#,
            #"{"type":"gesture","kind":"hold","fingers":2,"phase":2}"#,
            #"{"type":"gesture","kind":"hold","fingers":2,"phase":3,"extra":0}"#,
            #"{"type":"gesture","kind":"tap","fingers":true,"count":1}"#,
            #"{"type":"gesture","kind":"tap","fingers":2,"phase":1}"#,
            #"{"type":"gesture","kind":"tap","fingers":6,"count":1}"#,
            #"{"type":"gesture","kind":"tap","fingers":2,"count":4}"#,
            #"{"type":"gesture","kind":"press","fingers":3,"state":1.5}"#,
            #"{"type":"gesture","kind":"press","fingers":3,"state":2}"#,
            #"{"type":"gesture","kind":"pinch","fingers":2,"phase":1,"scale":1.1,"angle":0,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"pinch","fingers":2,"phase":2,"scale":0.009,"angle":0,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"pinch","fingers":4,"phase":2,"scale":100.1,"angle":0,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"pinch","fingers":2,"phase":2,"scale":1,"angle":361,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"pinch","fingers":3,"phase":2,"scale":"1","angle":0,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"pinch","fingers":2,"phase":3,"scale":1,"angle":1,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"pinch","fingers":2,"phase":4,"scale":1,"angle":0,"dx":0,"dy":1}"#,
            #"{"type":"gesture","kind":"swipe","fingers":2,"phase":1,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"swipe","fingers":4,"phase":5,"dx":0,"dy":0}"#,
            #"{"type":"gesture","kind":"swipe","fingers":3,"phase":1,"dx":1,"dy":0}"#,
            #"{"type":"gesture","kind":"swipe","fingers":3,"phase":2,"dx":-16385,"dy":0}"#,
            #"{"type":"gesture","kind":"swipe","fingers":5,"phase":2,"dx":0,"dy":false}"#,
            #"{"type":"gesture","kind":"swipe","fingers":3,"phase":2,"dx":0}"#,
            #"{"type":"gesture","kind":"swipe","fingers":3,"phase":2,"dx":0,"dy":0,"angle":0}"#,
            #"{"type":"scroll","phase":1,"source":2,"dx":0,"dy":0,"edge":"Right"}"#,
            #"{"type":"scroll","phase":1,"source":2,"dx":0,"dy":0,"edge":null}"#,
            #"{"type":"scroll","phase":2,"source":2,"dx":0,"dy":0,"edge":"right"}"#,
            #"{"type":"scroll","phase":3,"source":2,"dx":0,"dy":0,"edge":"left"}"#,
            #"{"type":"scroll","phase":1,"source":1,"dx":0,"dy":0,"edge":"right"}"#,
            #"{"type":"scroll","phase":1,"dx":0,"dy":0,"edge":"right"}"#,
        ]
        f.clear()
        for json in invalid {
            do {
                try f.send(json)
                check(false, "rejects malformed gesture or edge: \(json)")
            } catch is SenderError {
                check(true, "rejects malformed gesture or edge: \(json)")
            } catch {
                check(false, "expected SenderError for \(json): \(error)")
            }
        }
        check(f.hid.posted.isEmpty && f.session.posted.isEmpty, "malformed gesture or edge frames post no events")
    }

    static func code(_ text: String) throws -> Data {
        let bytes = Array(text.utf8)
        return try bytes.withUnsafeBufferPointer { try PairingCode.decode($0) }
    }

    static func pairingTests() {
        check((try? code("AAAAAAAAAAAAAAAAAAAAAAAAAA")) == Data(count: 16), "decodes the all-zero code")
        check((try? code("77777777777777777777777774")) == Data(repeating: 0xff, count: 16), "decodes the all-ones code")
        check((try? code("77777-77777-7777-7777-7777-7774")) == Data(repeating: 0xff, count: 16),
              "accepts the grouped display form")
        check((try? code("aaaaa aaaaa-aaaa aaaa-aaaa-aaaa")) == Data(count: 16), "is case-insensitive and ignores spaces")
        expectThrow("refuses 25 characters") { _ = try code("AAAAAAAAAAAAAAAAAAAAAAAAA") }
        expectThrow("refuses 27 characters") { _ = try code("AAAAAAAAAAAAAAAAAAAAAAAAAAA") }
        expectThrow("refuses non-canonical trailing bits") { _ = try code("AAAAAAAAAAAAAAAAAAAAAAAAAB") }
        expectThrow("refuses characters outside base32") { _ = try code("AAAAAAAAAAAAAAAAAAAAAAAAA1") }
        expectThrow("refuses base32 padding") { _ = try code("AAAAAAAAAAAAAAAAAAAAAAAAAA======") }
    }

    static func inputTests() {
        let recorder = Recorder()
        let input = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                sink: { recorder.events.append($0.type); recorder.posted.append($0) })
        do {
            try input.handle(["type": "pointer", "x": 0.5, "y": 0.5])
            check(recorder.events == [.mouseMoved], "pointer move posts a mouse-moved event")
        } catch {
            check(false, "pointer move: \(error)")
        }
        recorder.events.removeAll()
        expectThrow("pointer coordinates outside [0,1] are refused") {
            try input.handle(["type": "pointer", "x": 1.5, "y": 0.5])
        }
        recorder.events.removeAll()
        do {
            try input.handle(["type": "button", "button": 273, "state": 1, "x": 0.1, "y": 0.1])
            try input.handle(["type": "cancel", "scope": "all"])
            check(recorder.events == [.rightMouseDown, .rightMouseUp], "cancel releases a held secondary button")
        } catch {
            check(false, "button then cancel: \(error)")
        }
        recorder.events.removeAll()
        expectThrow("an unknown button code is refused") {
            try input.handle(["type": "button", "button": 275, "state": 1, "x": 0.1, "y": 0.1])
        }
        recorder.events.removeAll()
        do {
            let key: [String: Any] = ["type": "key", "device": 1, "code": 30, "keysym": 0x61,
                                      "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"]
            try input.handle(key)
            var release = key
            release["state"] = 0
            try input.handle(release)
            check(recorder.events.count == 2 && recorder.events[0] == .keyDown && recorder.events[1] == .keyUp,
                  "logical key press and release produce a matched key pair")
        } catch {
            check(false, "logical key pair: \(error)")
        }
        recorder.events.removeAll()
        expectThrow("a key without logical mapping is refused") {
            try input.handle(["type": "key", "device": 1, "code": 30, "keysym": 0x61,
                              "modifiers": 0, "locks": 0, "state": 1])
        }
        expectThrow("a non-Unicode, non-special keysym without a physical code is refused") {
            try input.handle(["type": "key", "device": 1, "code": 0, "keysym": 0x1000,
                              "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"])
        }
        recorder.events.removeAll()
        do {
            try input.handle(["type": "scroll", "dx": 0, "dy": -5, "phase": 2, "source": 0])
            check(recorder.events == [.scrollWheel], "numeric CG scroll phase posts a scroll event")
        } catch {
            check(false, "scroll with numeric phase: \(error)")
        }
        expectThrow("a scroll phase outside 0...4 is refused") {
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 5, "source": 0])
        }
        expectThrow("a scroll source outside 0...4 is refused") {
            try input.handle(["type": "scroll", "dx": 0, "dy": 1, "phase": 2, "source": 5])
        }
        expectThrow("scroll begin with non-zero deltas is refused") {
            try input.handle(["type": "scroll", "dx": 3, "dy": 0, "phase": 1, "source": 2])
        }
        recorder.events.removeAll()
        do {
            // begin, then cancel(): cancel must end the open gesture.
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 1, "source": 2])
            try input.handle(["type": "cancel", "scope": "all"])
            check(recorder.events == [.scrollWheel, .scrollWheel], "cancel ends an open scroll gesture")
        } catch {
            check(false, "scroll gesture cancel: \(error)")
        }
        recorder.events.removeAll()
        do {
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 1, "source": 2])
            try input.handle(["type": "scroll", "dx": 0, "dy": 0, "phase": 3, "source": 2])
            try input.handle(["type": "cancel", "scope": "all"])
            check(recorder.events == [.scrollWheel, .scrollWheel], "an ended gesture is not ended again by cancel")
        } catch {
            check(false, "scroll begin/end: \(error)")
        }
        expectThrow("a cancel with a non-'all' scope is refused") {
            try input.handle(["type": "cancel", "scope": "some"])
        }
        // Sub-pixel pointer residual accumulation: small fractional deltas accumulate
        // cleanly into integer CGEvent deltas while cursor position advances smoothly.
        do {
            let subRecorder = Recorder()
            let subInput = RemoteInput(bounds: { CGRect(x: 0, y: 0, width: 1920, height: 1200) },
                                       sink: { subRecorder.posted.append($0) })
            try subInput.handle(["type": "pointer", "x": 0.5, "y": 0.5])
            let startX = subRecorder.posted[0].location.x
            let startY = subRecorder.posted[0].location.y
            subRecorder.posted.removeAll()
            for _ in 0..<3 {
                try subInput.handle(["type": "pointer", "x": 0.5, "y": 0.5, "dx": 0.4, "dy": -0.4])
            }
            let dxs = subRecorder.posted.map { $0.getIntegerValueField(.mouseEventDeltaX) }
            let dys = subRecorder.posted.map { $0.getIntegerValueField(.mouseEventDeltaY) }
            let endX = subRecorder.posted.last!.location.x
            let endY = subRecorder.posted.last!.location.y
            check(dxs == [0, 1, 0] && dxs.reduce(0, +) == 1
                  && dys == [0, -1, 0] && dys.reduce(0, +) == -1
                  && abs((endX - startX) - 1.2) < 0.001
                  && abs((endY - startY) - (-1.2)) < 0.001,
                  "sub-pixel pointer deltas accumulate residuals without dropping fractional movement")
            // Cancel must clear fractional residuals.
            try subInput.handle(["type": "cancel", "scope": "all"])
            subRecorder.posted.removeAll()
            try subInput.handle(["type": "pointer", "x": 0.5, "y": 0.5, "dx": 0.4, "dy": 0.0])
            check(subRecorder.posted.count == 1 && subRecorder.posted[0].getIntegerValueField(.mouseEventDeltaX) == 0,
                  "cancel resets sub-pixel pointer delta residuals")
        } catch {
            check(false, "sub-pixel pointer residual accumulation: \(error)")
        }
    }

    // Multi-session coordination: one shared virtual keyboard with union HID
    // state, per-session cancel isolation, shared pointer and button refcounts.
    static func multiSessionTests() {
        let bounds = { CGRect(x: 0, y: 0, width: 1920, height: 1200) }

        // 1. HID union. A holds Shift, B holds 'a' and cancels: Shift stays in
        // the shared report and nothing resets. A's cancel releases it and resets.
        do {
            let fakeHid = FakeVirtualKeyboard(ready: true)
            let coordinator = InputCoordinator(live: false, virtualKeyboard: fakeHid)
            let recA = Recorder(), recB = Recorder()
            let inputA = RemoteInput(bounds: bounds, sink: { recA.posted.append($0) }, coordinator: coordinator)
            let inputB = RemoteInput(bounds: bounds, sink: { recB.posted.append($0) }, coordinator: coordinator)
            do {
                try inputA.handle(["type": "key", "device": 1, "code": 42, "keysym": 0xffe1,
                                   "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"])
                try inputB.handle(["type": "key", "device": 2, "code": 30, "keysym": 0x61,
                                   "modifiers": 0, "locks": 0, "state": 1, "mapping": "logical"])
                check(fakeHid.keyboardReports.last?.0 == 0x02 && fakeHid.keyboardReports.last?.1 == [0x04],
                      "two sessions share one keyboard report: A's Shift with B's key")
                try inputB.handle(["type": "cancel", "scope": "all"])
                check(fakeHid.keyboardReports.last?.0 == 0x02 && fakeHid.keyboardReports.last?.1 == [] && fakeHid.resets == 0,
                      "session B cancel keeps session A's Shift held and does not reset the virtual keyboard")
                try inputA.handle(["type": "cancel", "scope": "all"])
                check(fakeHid.resets == 1, "the last session to release resets the virtual keyboard once")
            } catch {
                check(false, "multi-session HID union: \(error)")
            }
        }

        // 2. Fallback keys. Both sessions hold the same physical key. A's cancel
        // must not post a key-up while B still holds it; B's release then does.
        do {
            let coordinator = InputCoordinator(live: false, virtualKeyboard: nil)
            let recA = Recorder(), recB = Recorder()
            let inputA = RemoteInput(bounds: bounds, sink: { recA.posted.append($0) }, coordinator: coordinator)
            let inputB = RemoteInput(bounds: bounds, sink: { recB.posted.append($0) }, coordinator: coordinator)
            do {
                try inputA.handle(["type": "key", "device": 1, "code": 30, "keysym": 0,
                                   "modifiers": 0, "locks": 0, "state": 1, "mapping": "physical"])
                try inputB.handle(["type": "key", "device": 2, "code": 30, "keysym": 0,
                                   "modifiers": 0, "locks": 0, "state": 1, "mapping": "physical"])
                let postedBeforeCancel = recA.posted.count
                try inputA.handle(["type": "cancel", "scope": "all"])
                check(recA.posted.count == postedBeforeCancel && !recA.posted.contains(where: { $0.type == .keyUp }),
                      "session A cancel does not release a key that session B still holds")
                try inputB.handle(["type": "key", "device": 2, "code": 30, "keysym": 0,
                                   "modifiers": 0, "locks": 0, "state": 0, "mapping": "physical"])
                check(recB.posted.last?.type == .keyUp && recB.posted.last?.getIntegerValueField(.keyboardEventKeycode) == 0,
                      "session B releases the shared key once no other session holds it")
            } catch {
                check(false, "multi-session fallback keys: \(error)")
            }
        }

        // 3. Shared pointer and buttons. One press for the button and one release
        // at the end. Session B's motion while A holds the button drags it.
        do {
            let coordinator = InputCoordinator(live: false, virtualKeyboard: nil)
            let recA = Recorder(), recB = Recorder()
            let inputA = RemoteInput(bounds: bounds, sink: { recA.posted.append($0) }, coordinator: coordinator)
            let inputB = RemoteInput(bounds: bounds, sink: { recB.posted.append($0) }, coordinator: coordinator)
            do {
                try inputA.handle(["type": "pointer", "x": 0.5, "y": 0.5])
                try inputA.handle(["type": "button", "button": 272, "state": 1, "x": 0.5, "y": 0.5])
                try inputB.handle(["type": "button", "button": 272, "state": 1, "x": 0.5, "y": 0.5])
                let allPosted = recA.posted + recB.posted
                check(allPosted.filter { $0.type == .leftMouseDown }.count == 1,
                      "a button pressed by two sessions produces a single mouse-down")
                try inputB.handle(["type": "pointer", "x": 0.5, "y": 0.5, "dx": 10, "dy": 0])
                check(recB.posted.last?.type == .leftMouseDragged,
                      "motion from session B drags the button held by session A")
                try inputA.handle(["type": "button", "button": 272, "state": 0, "x": 0.5, "y": 0.5])
                let upsAfterA = (recA.posted + recB.posted).filter { $0.type == .leftMouseUp }.count
                try inputB.handle(["type": "button", "button": 272, "state": 0, "x": 0.5, "y": 0.5])
                let upsAfterB = (recA.posted + recB.posted).filter { $0.type == .leftMouseUp }.count
                check(upsAfterA == 0 && upsAfterB == 1,
                      "the mouse button is released only when the last session lets go")
            } catch {
                check(false, "shared pointer and button refcounts: \(error)")
            }
        }

        // 4. Each concurrent session owns a distinct Quartz tablet device ID.
        do {
            let coordinator = InputCoordinator(live: false, virtualKeyboard: nil)
            let first = RemoteInput(bounds: bounds, sink: { _ in }, coordinator: coordinator)
            let second = RemoteInput(bounds: bounds, sink: { _ in }, coordinator: coordinator)
            check(first.tabletDeviceID != second.tabletDeviceID,
                  "concurrent sessions receive distinct tablet device IDs")
        }
    }
}
