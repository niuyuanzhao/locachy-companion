// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import IOKit.pwr_mgt
import Metal
import ScreenCaptureKit
import VideoToolbox

enum SenderLog {
    static func info(_ text: String) { fputs("locachy-macos: \(text)\n", stderr) }
}

@available(macOS 14.0, *)
final class CaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let transport: SecureTransport
    private let panel: Panel
    private let hostIDOverride: String?
    private let inputCoordinator: InputCoordinator
    private let sampleQueue = DispatchQueue(label: "locachy.macos.capture", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "locachy.macos.send", qos: .userInteractive)
    let inputQueue: DispatchQueue
    private let lock = NSLock()
    private var display: ReceiverDisplay?
    // Main thread, before the session stops: the receiver was lost and may be back soon.
    var keepsDisplay = false
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var input: RemoteInput?
    private var modeTask: Task<Void, Never>?
    private var capsSyncNegotiated: Bool { panel.supportedInput.contains("capsLock") }
    private var screenStateNegotiated: Bool { panel.supportedInput.contains("screenState") }
    private var refineTimer: DispatchSourceTimer?
    private struct CapturedPicture {
        let image: CVImageBuffer
        let pts: CMTime
    }
    // Under `lock`: the waiting picture, keyframe request and receiver window.
    private var frames: FrameWindow<CapturedPicture>
    private var stopped = false
    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
    private var pacer: FramePacer
    private var cachedScrollScale = 1.0
    private var capturedDisplay: CGDirectDisplayID = 0 // Under `lock`.
    // Sample queue: where the last picture came from, and the check of a wrong one.
    private var shownRect: CGRect?
    private var sourceCheck: DispatchWorkItem?
    private var sourceRepairs = 0 // Under `lock`; until a picture of its own display comes.
    private var framesEncoded: UInt64 = 0
    private var framesDropped: UInt64 = 0
    private var totalEncodeMs = 0.0
    // Transport queue: the live numbers, at most once per FrameStats.period.
    private let onStats: ((FrameStats) -> Void)?
    private var activeCodec = "h264"
    private var loggedHEVCChroma = false // Under lock; one check on the first encoded sample.
    private var recovering = false
    private var resetting = false
    private var captureWidth = 0
    private var captureHeight = 0
    private var wakeAssertion: IOPMAssertionID = 0
    // Main actor: the Mac's own screen is off (its displays sleep, or its
    // session is locked or away from the console). The capture is stopped and
    // the receiver told (screenState) while it is; input keeps flowing, and the
    // mode watcher restarts both once the screen is back.
    private var screenOff = false
    private var activityToken: NSObjectProtocol?
    private var consecutiveEncodeErrors = 0
    private var reconfigContext: UnsafeMutableRawPointer?
    private var metalScaler: MetalImageScaler?
    private var metalScalerInitialized = false
    private lazy var ciContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        }
        return CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    }()
    private var scalePool: CVPixelBufferPool?
    private let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)

    init(transport: SecureTransport, panel: Panel,
         hostIDOverride: String? = nil,
         inputCoordinator: InputCoordinator = .shared,
         inputQueue: DispatchQueue? = nil,
         onStats: ((FrameStats) -> Void)? = nil) {
        self.transport = transport
        self.panel = panel
        self.pacer = FramePacer(fps: panel.fps)
        self.frames = FrameWindow(acknowledged: panel.frameAck, fps: panel.fps)
        self.hostIDOverride = hostIDOverride
        self.inputCoordinator = inputCoordinator
        self.inputQueue = inputQueue ?? inputCoordinator.queue
        self.onStats = onStats
    }

    private static let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
        let session = Unmanaged<CaptureSession>.fromOpaque(userInfo).takeUnretainedValue()
        DispatchQueue.main.async { [weak session] in
            session?.refreshDisplayState()
        }
    }

    private func updateScrollScale(displayID: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(displayID)
        let scale = bounds.width > 0 ? bounds.width / Double(max(1, panel.width)) : 1.0
        lock.withLock { cachedScrollScale = scale; capturedDisplay = displayID }
    }

    @MainActor
    private func refreshDisplayState() {
        if let id = display?.id { updateScrollScale(displayID: id) }
        inputQueue.async { [weak self] in
            self?.input?.invalidateDisplayCache()
        }
    }

    @MainActor
    private func watchReconfiguration(_ on: Bool) {
        if let ctx = reconfigContext {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigurationCallback, ctx)
            reconfigContext = nil
        }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if on, CGDisplayRegisterReconfigurationCallback(Self.displayReconfigurationCallback, ctx) == .success {
            reconfigContext = ctx
        }
    }

    @MainActor
    private func startStream(_ target: SCDisplay, _ mode: SavedDisplayMode) async throws {
        captureWidth = mode.pixelsWide
        captureHeight = mode.pixelsHigh
        let capture = SCStream(filter: SCContentFilter(display: target, excludingWindows: []),
                               configuration: makeStreamConfiguration(width: captureWidth, height: captureHeight), delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        stream = capture
        requestKeyframe()
        try await capture.startCapture()
    }

    @MainActor
    private func stopStream() async {
        guard let active = stream else { return }
        stream = nil
        try? active.removeStreamOutput(self, type: .screen)
        try? await active.stopCapture()
    }

    @MainActor
    func pauseForReset() async {
        guard !isStopped else { return }
        resetting = true
        modeTask?.cancel(); modeTask = nil
        watchReconfiguration(false)
        await stopStream()
        quietSampleQueue()
        lock.withLock { frames.discardWaiting() }
    }

    @MainActor
    func resumeAfterReset() async {
        defer { resetting = false }
        guard !isStopped else { return }
        do {
            guard let display, let id = display.id, let mode = display.mode else {
                throw SenderError("the virtual display is gone")
            }
            let target = try await shareable(id)
            guard !isStopped else { return }
            updateScrollScale(displayID: id)
            inputQueue.sync { self.input?.updateDisplayID(id) }
            watchReconfiguration(true)
            // While the Mac's screen is off the capture stays stopped; the mode
            // watcher starts it once the screen is back.
            if !screenOff { try await startStream(target, mode) }
            guard !isStopped else { await stopStream(); return }
            startModeWatcher(display, id: id, initialTarget: mode)
            SenderLog.info("\(describe(display, mode)) resumed after the reset")
        } catch {
            guard !isStopped else { return }
            SenderLog.info("Capture restart after virtual-display reset failed: \(error)")
            transport.stop("Capture restart after virtual-display reset failed: \(error)")
        }
    }

    @MainActor
    private func describe(_ display: ReceiverDisplay, _ mode: SavedDisplayMode) -> String {
        let serial = String(format: "0x%08x", display.serial ?? display.identity.serialNum)
        return "Extended display \(display.id ?? 0) (\(display.identity.name), serial=\(serial)) at \(mode.pointsWide)x\(mode.pointsHigh) (cap=\(mode.pixelsWide)x\(mode.pixelsHigh))"
    }

    // Main actor: CGVirtualDisplay installs its WindowServer callbacks on main.
    @MainActor
    func start() async throws {
        try Task.checkCancellation()
        do {
            // Connecting wakes the Mac's displays, as plugging in a monitor
            // does, but never keeps them on: macOS's own display sleep
            // applies, and input from the receiver counts as user activity
            // (Input.handle). The activity keeps the Mac out of idle system
            // sleep while connected, so the link survives the displays sleeping.
            IOPMAssertionDeclareUserActivity("LOCachy Extended Display" as CFString, kIOPMUserActiveLocal, &wakeAssertion)
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "LOCachy Extended Display streaming"
            )
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
            try await DisplaySetupGate.shared.run {
                let display = try await ReceiverDisplays.shared.display(for: self.panel, hostID: self.hostIDOverride)
                self.display = display
                display.session = self
                do { try await self.beginCapture(display) } catch {
                    await self.stopStream()
                    self.display = nil
                    await ReceiverDisplays.shared.leave(display, lost: self.keepsDisplay)
                    throw error
                }
            }
        } catch {
            await stop("Capture setup failed: \(error)")
            throw error
        }
    }

    @MainActor
    private func beginCapture(_ display: ReceiverDisplay) async throws {
        guard let id = display.id, let mode = display.mode else { throw SenderError("The virtual display is gone") }
        let target = try await shareable(id)
        try Task.checkCancellation()
        try configureEncoder(width: panel.width, height: panel.height)
        updateScrollScale(displayID: id)
        let remoteInput = RemoteInput(displayID: id, coordinator: inputCoordinator, capsSyncNegotiated: capsSyncNegotiated)
        inputQueue.sync { self.input = remoteInput }
        watchReconfiguration(true)
        transport.onVideoDrained = { [weak self] in
            self?.sampleQueue.async { [weak self] in
                self?.drainPendingFrame(forceAdmission: false)
            }
        }
        // Kept after stop: acknowledgements of frames already sent stay valid.
        transport.onFrameShown = { [weak self] in try self?.frameShown() }
        // Snapshot first: the receiver accepts capsLockState right after welcome, and
        // every later Mac change is broadcast through the same ordered transport.
        if capsSyncNegotiated {
            inputCoordinator.registerCapsLockSubscriber(sessionID: remoteInput.sessionID) { [weak self] state in
                self?.transport.sendObject(["type": "capsLockState", Wire.capsLockStateField: state])
            }
        }
        transport.sendObject(["type": "streamConfig", "codec": activeCodec, "width": panel.width,
                              "height": panel.height, "framesPerSecond": panel.fps])
        if Self.macScreenOff() {
            // Connected while the Mac's screen is off: the receiver's panel
            // follows it, and the mode watcher starts the capture once it is on.
            screenOff = true
            if screenStateNegotiated { transport.sendObject(["type": "screenState", "on": false]) }
            SenderLog.info("The Mac's screen is off or locked; capture starts when it is on")
        } else {
            try await startStream(target, mode)
        }
        try Task.checkCancellation()
        startModeWatcher(display, id: id, initialTarget: mode)
        SenderLog.info("\(describe(display, mode)) is active (out=\(panel.width)x\(panel.height), \(activeCodec), \(panel.identityKey))")
        if !panel.frameAck { SenderLog.info(FrameStats.unavailableLine(receiver: panel.displayLabel)) }
    }

    private func makeStreamConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(max(1, panel.fps)))
        configuration.queueDepth = 4
        let nativeSize = (width == panel.width && height == panel.height)
        if nativeSize && (panel.codec == "hevc420" || panel.codec == "h264" || activeCodec == "h264") {
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        } else {
            // Keep full-chroma 32BGRA for 4:4:4 codecs and for scaled modes so
            // MPS GPU scaling runs in RGB before 4:2:0 encoding.
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
        }
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.shouldBeOpaque = true
        configuration.showsCursor = true
        return configuration
    }

    private enum RebuildResult {
        case succeeded
        case skipped
        case failed(Error)
    }

    private static func isPermissionDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamError.errorDomain && ns.code == SCStreamError.userDeclined.rawValue
    }

    @MainActor
    private func rebuildStream(id: CGDirectDisplayID, sourceWidth: Int, sourceHeight: Int, replacing: Bool = false) async -> RebuildResult {
        guard !stopped, !recovering, !resetting, !screenOff else { return .skipped }
        recovering = true
        defer { recovering = false }
        try? await Task.sleep(for: .milliseconds(60))
        guard !stopped, !resetting, !screenOff else { return .skipped }
        let updated: SCDisplay
        do {
            updated = try await shareable(id)
        } catch {
            return (stopped || resetting || screenOff) ? .skipped : .failed(error)
        }
        guard !stopped, !resetting, !screenOff else { return .skipped }
        captureWidth = sourceWidth
        captureHeight = sourceHeight
        let cfg = makeStreamConfiguration(width: sourceWidth, height: sourceHeight)
        let filter = SCContentFilter(display: updated, excludingWindows: [])
        if let active = stream, !replacing {
            do {
                try await active.updateContentFilter(filter)
                try await active.updateConfiguration(cfg)
                requestKeyframe()
                return (stopped || resetting || screenOff) ? .skipped : .succeeded
            } catch {
                // Fall through to full SCStream replacement if in-place update fails.
            }
        }
        guard !stopped, !resetting, !screenOff else { return .skipped }
        let oldStream = stream
        let replacement = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try replacement.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            stream = replacement
            requestKeyframe()
            try await replacement.startCapture()
            if stopped || resetting || screenOff {
                try? replacement.removeStreamOutput(self, type: .screen)
                try? await replacement.stopCapture()
                if let oldStream, oldStream !== replacement {
                    try? oldStream.removeStreamOutput(self, type: .screen)
                    try? await oldStream.stopCapture()
                }
                if stream === replacement { stream = nil }
                return .skipped
            }
            if let oldStream, oldStream !== replacement {
                try? oldStream.removeStreamOutput(self, type: .screen)
                try? await oldStream.stopCapture()
            }
            return .succeeded
        } catch {
            if stopped || resetting || screenOff {
                if let oldStream, oldStream !== replacement {
                    try? oldStream.removeStreamOutput(self, type: .screen)
                    try? await oldStream.stopCapture()
                }
                if stream === replacement { stream = nil }
                return .skipped
            } else if stream === replacement {
                stream = oldStream
            }
            return .failed(error)
        }
    }

    /// The Mac's own screen is off: its displays sleep, or its login session is
    /// locked or switched away from the console. ScreenCaptureKit captures
    /// nothing then, so the receiver's panel follows (screenState).
    private static func macScreenOff() -> Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let onConsole = session[kCGSessionOnConsoleKey] as? Bool, !onConsole { return true }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// The Mac's screen went off or came back: the receiver is told, and the
    /// capture stops or restarts (with a keyframe). Input is never paused.
    @MainActor
    private func screenTurned(off: Bool) async {
        guard off != screenOff, !stopped, !resetting else { return }
        screenOff = off
        if screenStateNegotiated { transport.sendObject(["type": "screenState", "on": !off]) }
        guard off else {
            SenderLog.info("The Mac's screen is on; capture resumes")
            await recoverStream()
            return
        }
        SenderLog.info("The Mac's screen is off or locked; capture pauses\(screenStateNegotiated ? " and the receiver's panel follows" : "")")
        await stopStream()
    }

    @MainActor
    private func recoverStream(replacing: Bool = false) async {
        try? await Task.sleep(for: .milliseconds(150))
        guard !stopped, !resetting, !screenOff, let id = display?.id else { return }
        // The capture cannot run while the Mac's screen is off; the mode
        // watcher restarts it when the screen is back.
        if Self.macScreenOff() { await screenTurned(off: true); return }
        let m = CGDisplayCopyDisplayMode(id)
        if case .failed(let error) = await rebuildStream(id: id, sourceWidth: m?.pixelWidth ?? panel.width,
                                                         sourceHeight: m?.pixelHeight ?? panel.height, replacing: replacing) {
            if Self.macScreenOff() { await screenTurned(off: true); return }
            SenderLog.info("Capture stream recovery failed: \(error)")
            transport.stop("Capture stream recovery failed: \(error)")
        }
    }

    @MainActor
    private func startModeWatcher(_ display: ReceiverDisplay, id: CGDirectDisplayID, initialTarget: SavedDisplayMode) {
        let settleUntil = ProcessInfo.processInfo.systemUptime + 2.0
        var lastSize = CGSize(width: initialTarget.pointsWide, height: initialTarget.pointsHigh)
        var lastPixels = CGSize(width: initialTarget.pixelsWide, height: initialTarget.pixelsHigh)
        var correctedDuringSettle = false
        var tried1xPanel = initialTarget.pointsWide == panel.width && initialTarget.pointsHigh == panel.height
        var rebuildFailures = 0
        var nextRebuildAt = 0.0
        modeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !self.stopped, !self.resetting else { continue }
                let off = Self.macScreenOff()
                if off != self.screenOff { await self.screenTurned(off: off); continue }
                if off { continue }
                // On, but no capture (a restart skipped while another rebuild ran): start it.
                if self.stream == nil, !self.recovering { await self.recoverStream(); continue }
                guard var m = CGDisplayCopyDisplayMode(id) else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                if now < settleUntil {
                    if m.width != initialTarget.pointsWide || m.height != initialTarget.pointsHigh ||
                       (initialTarget.pointsWide != self.panel.width &&
                        (m.pixelWidth != initialTarget.pixelsWide || m.pixelHeight != initialTarget.pixelsHigh)) {
                        correctedDuringSettle = true
                        await DisplaySetupGate.shared.run {
                            guard !Task.isCancelled, !self.stopped, !self.resetting else { return }
                            display.select(initialTarget)
                        }
                    }
                    continue
                }
                if correctedDuringSettle {
                    correctedDuringSettle = false
                    if m.width == initialTarget.pointsWide, m.height == initialTarget.pointsHigh,
                       (m.pixelWidth != Int(lastPixels.width) || m.pixelHeight != Int(lastPixels.height)) {
                        self.refreshDisplayState()
                        switch await self.rebuildStream(id: id, sourceWidth: m.pixelWidth, sourceHeight: m.pixelHeight) {
                        case .succeeded:
                            rebuildFailures = 0
                            nextRebuildAt = 0
                            lastSize = CGSize(width: m.width, height: m.height)
                            lastPixels = CGSize(width: m.pixelWidth, height: m.pixelHeight)
                        case .skipped:
                            continue
                        case .failed(let error):
                            rebuildFailures += 1
                            SenderLog.info("Capture stream rebuild failed (\(rebuildFailures)/5): \(error)")
                            if CaptureSession.isPermissionDenied(error) || rebuildFailures >= 5 {
                                self.transport.stop("Capture stream rebuild failed: \(error)")
                                return
                            }
                            let delay = min(15.0, Double(1 << min(rebuildFailures - 1, 4)))
                            nextRebuildAt = ProcessInfo.processInfo.systemUptime + delay
                            continue
                        }
                    }
                }
                if m.width == self.panel.width, m.height == self.panel.height, m.pixelWidth > self.panel.width {
                    if !tried1xPanel {
                        tried1xPanel = true
                        await DisplaySetupGate.shared.run {
                            guard !Task.isCancelled, !self.stopped, !self.resetting else { return }
                            display.select(SavedDisplayMode(pointsWide: self.panel.width, pointsHigh: self.panel.height,
                                                            pixelsWide: self.panel.width, pixelsHigh: self.panel.height))
                        }
                        if let updated = CGDisplayCopyDisplayMode(id) { m = updated }
                    }
                } else if m.width != self.panel.width || m.height != self.panel.height {
                    tried1xPanel = false
                }
                let size = CGSize(width: m.width, height: m.height)
                let pixels = CGSize(width: m.pixelWidth, height: m.pixelHeight)
                guard size.width > 0, size.height > 0, (size != lastSize || pixels != lastPixels) else {
                    rebuildFailures = 0
                    nextRebuildAt = 0
                    continue
                }
                guard ProcessInfo.processInfo.systemUptime >= nextRebuildAt else { continue }
                self.refreshDisplayState()
                switch await self.rebuildStream(id: id, sourceWidth: m.pixelWidth, sourceHeight: m.pixelHeight) {
                case .succeeded:
                    rebuildFailures = 0
                    nextRebuildAt = 0
                case .skipped:
                    continue
                case .failed(let error):
                    rebuildFailures += 1
                    SenderLog.info("Capture stream rebuild failed (\(rebuildFailures)/5): \(error)")
                    if CaptureSession.isPermissionDenied(error) || rebuildFailures >= 5 {
                        self.transport.stop("Capture stream rebuild failed: \(error)")
                        return
                    }
                    let delay = min(15.0, Double(1 << min(rebuildFailures - 1, 4)))
                    nextRebuildAt = ProcessInfo.processInfo.systemUptime + delay
                    continue
                }
                lastSize = size
                lastPixels = pixels
                let chosen = SavedDisplayMode(
                    pointsWide: m.width, pointsHigh: m.height,
                    pixelsWide: m.pixelWidth, pixelsHigh: m.pixelHeight)
                DisplayModeDB.shared.save(for: self.panel, mode: chosen, allowedPointSizes: display.pointSizes)
                SenderLog.info("Updated capture stream for scaled mode \(m.width)x\(m.height) (px=\(m.pixelWidth)x\(m.pixelHeight))")
            }
        }
    }

    @MainActor
    private func shareable(_ id: CGDirectDisplayID) async throws -> SCDisplay {
        for _ in 0..<40 {
            try Task.checkCancellation()
            let displays = try await SCShareableContent.current.displays
            if let match = displays.first(where: { $0.displayID == id && $0.width > 0 && $0.height > 0 }) {
                return match
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw SenderError("The virtual display did not appear in ScreenCaptureKit")
    }

    private func isUsingHardwareEncoder(_ session: VTCompressionSession) -> Bool {
        var dict: CFDictionary?
        guard VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &dict) == noErr else { return false }
        let out = UnsafeMutablePointer<CFTypeRef?>.allocate(capacity: 1)
        out.initialize(to: nil)
        defer { out.deinitialize(count: 1); out.deallocate() }
        let status = VTSessionCopyProperty(
            session,
            key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: nil,
            valueOut: out)
        guard status == noErr, let boolVal = out.pointee as? Bool else { return false }
        return boolVal
    }

    private func configureEncoder(width: Int, height: Int) throws {
        var created: VTCompressionSession?
        // Omit EnableLowLatencyRateControl: it can select software H.264
        // encoding or silently downgrade HEVC 4:4:4 to 4:2:0.
        let hwSpec: CFDictionary = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue
        ] as CFDictionary
        let bgraAttrs: CFDictionary = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue!
        ] as CFDictionary
        if panel.codec == "hevc444" || panel.codec == "hevc" || panel.codec == "hevc420" {
            let want444 = panel.codec == "hevc444" || panel.codec == "hevc"
            let attrs: CFDictionary? = want444 ? bgraAttrs : nil
            var status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: hwSpec, imageBufferAttributes: attrs, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
            if created == nil {
                status = VTCompressionSessionCreate(
                    allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                    encoderSpecification: nil, imageBufferAttributes: attrs, compressedDataAllocator: nil,
                    outputCallback: nil, refcon: nil, compressionSessionOut: &created)
            }
            if status == noErr, let session = created {
                let status444 = want444 ? VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                                               value: "HEVC_Main444_AutoLevel" as CFString) : nil
                if status444 != noErr {
                    if let status444 {
                        SenderLog.info("HEVC 4:4:4 profile refused (status=\(status444)); trying HEVC Main (4:2:0)")
                    }
                    let status420 = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                                         value: kVTProfileLevel_HEVC_Main_AutoLevel)
                    if status420 != noErr {
                        SenderLog.info("HEVC Main (4:2:0) profile refused (status=\(status420)); trying the default profile")
                    }
                }
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 3600 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 60 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: panel.fps as CFNumber)
                if want444 {
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 80_000_000 as CFNumber)
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 0.94 as CFNumber)
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [16_000_000, 1.0] as CFArray)
                } else {
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 80_000_000 as CFNumber)
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 0.95 as CFNumber)
                    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [16_000_000, 1.0] as CFArray)
                }
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                status = VTCompressionSessionPrepareToEncodeFrames(session)
                if status == noErr {
                    lock.withLock { loggedHEVCChroma = false }
                    activeCodec = "hevc"
                    encoder = session
                    let profile = status444 == noErr ? "4:4:4" : "Main or default"
                    SenderLog.info("VideoToolbox encoder ready: requested=\(panel.codec), stream=\(activeCodec), profile=\(profile), hw=\(isUsingHardwareEncoder(session)); encoded chroma not yet verified")
                    return
                }
            }
            if let created { VTCompressionSessionInvalidate(created) }
            created = nil
            SenderLog.info("Could not create or prepare the \(panel.codec) encoder (status=\(status)); falling back to H.264")
        }
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: hwSpec, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if created == nil {
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let created else { throw SenderError("VideoToolbox encoder is unavailable") }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 3600 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 60 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: panel.fps as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: 60_000_000 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_Quality, value: 0.94 as CFNumber)
        // Bound burst size over a 100 ms window (still 96 Mbps peak) so an
        // idle-to-drag transition does not emit a ~1 MB spike frame.
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits, value: [1_200_000, 0.1] as CFArray)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        guard VTCompressionSessionPrepareToEncodeFrames(created) == noErr else {
            VTCompressionSessionInvalidate(created)
            throw SenderError("VideoToolbox could not prepare the encoder")
        }
        activeCodec = "h264"
        encoder = created
        SenderLog.info("VideoToolbox encoder ready: requested=\(panel.codec), stream=\(activeCodec), hw=\(isUsingHardwareEncoder(created))")
    }

    private enum SubmitOutcome {
        case submitted
        case idle // Nothing waits to be encoded.
        case windowFull // The receiver's next frameShown drains the waiting picture.
        case busy
        case paced(TimeInterval)
        case stopped
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sample), let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        if let statusRaw = info?[.status] as? Int, let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete && status != .started {
            return
        }
        if let screen = info?[.screenRect] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: screen), !rect.isEmpty {
            checkSource(rect)
        }
        let picture = CapturedPicture(image: image, pts: CMSampleBufferGetPresentationTimeStamp(sample))
        submitAndReschedule(picture, forceAdmission: false)
    }

    // Sample queue. After a virtual display went away, a new stream can deliver
    // the picture of another one (FB17797423). Nothing fails then; only the
    // place each picture was taken from tells, as in OpenDisplay's
    // CaptureSourceCheck. Displays that change places do the same for a moment,
    // so the last picture is looked at again later.
    private func checkSource(_ rect: CGRect) {
        shownRect = rect
        guard sourceCheck == nil else { return }
        guard showsAnotherDisplay(rect) else {
            lock.withLock { sourceRepairs = 0 }
            return
        }
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sourceCheck = nil
            guard let rect = self.shownRect, self.showsAnotherDisplay(rect) else { return }
            self.shownRect = nil
            Task { @MainActor [weak self] in await self?.repairSource(rect) }
        }
        sourceCheck = check
        sampleQueue.asyncAfter(deadline: .now() + 1.5, execute: check)
    }

    private func showsAnotherDisplay(_ rect: CGRect) -> Bool {
        let own = lock.withLock { capturedDisplay }
        guard rect != CGDisplayBounds(own) else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { $0 != own && CGDisplayBounds($0) == rect }
    }

    // A new stream for this display alone; if that does not help, all displays anew.
    @MainActor
    private func repairSource(_ rect: CGRect) async {
        guard !stopped, !resetting, !recovering, !screenOff, let display, let id = display.id else { return }
        let attempt = lock.withLock { sourceRepairs += 1; return sourceRepairs }
        guard attempt <= 3 else { return }
        let next = attempt == 3 ? "giving up" : "starting it again"
        SenderLog.info("The capture of \(display.identity.name) shows \(rect), not its own \(CGDisplayBounds(id)); \(next)")
        if attempt == 1 { await recoverStream(replacing: true) }
        if attempt == 2 { await ReceiverDisplays.shared.reset() }
    }

    private func drainPendingFrame(forceAdmission: Bool) {
        submitAndReschedule(nil, forceAdmission: forceAdmission)
    }

    // Sample queue only.
    private func submitAndReschedule(_ fresh: CapturedPicture?, forceAdmission: Bool) {
        switch submitFrame(fresh, forceAdmission: forceAdmission) {
        case .submitted, .idle, .windowFull, .stopped:
            refineTimer?.cancel()
            refineTimer = nil
        case .paced(let delay):
            scheduleRefinement(after: delay)
        case .busy:
            scheduleRefinement(after: FramePacer.busyFallbackDelay)
        }
    }

    // Transport queue: one frameShown from the receiver. A stray one throws,
    // and the transport closes the session with that reason.
    private func frameShown() throws {
        let now = ProcessInfo.processInfo.systemUptime
        let (drain, stats): (Bool, FrameStats?) = try lock.withLock {
            let stats = try frames.shown(at: now)
            return (!stopped && frames.waiting != nil, stats)
        }
        if let stats {
            SenderLog.info(stats.line(receiver: panel.displayLabel))
            onStats?(stats)
        }
        if drain {
            sampleQueue.async { [weak self] in
                self?.drainPendingFrame(forceAdmission: false)
            }
        }
    }

    private func scheduleRefinement(after delay: TimeInterval) {
        refineTimer?.cancel()
        let clampedDelay = max(FramePacer.minimumPacedDelay, delay)
        let delayUs = max(1_000, Int((clampedDelay * 1_000_000.0).rounded(.up)))
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now() + .microseconds(delayUs), leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.refineTimer?.cancel()
            self.refineTimer = nil
            self.drainPendingFrame(forceAdmission: true)
        }
        timer.resume()
        refineTimer = timer
    }

    private func resolveMetalScaler() -> MetalImageScaler? {
        if !metalScalerInitialized {
            metalScalerInitialized = true
            metalScaler = MetalImageScaler()
            if metalScaler == nil {
                SenderLog.info("MetalPerformanceShaders scaler unavailable; falling back to CoreImage")
            }
        }
        return metalScaler
    }

    private func scaledBuffer(_ image: CVImageBuffer) -> CVImageBuffer {
        let srcW = CVPixelBufferGetWidth(image), srcH = CVPixelBufferGetHeight(image)
        if srcW == panel.width && srcH == panel.height { return image }
        if scalePool == nil {
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 3
            ]
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: panel.width,
                kCVPixelBufferHeightKey: panel.height,
                kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue!,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &scalePool)
        }
        guard let pool = scalePool else { return image }
        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOpt) == kCVReturnSuccess, let dst = dstOpt else { return image }
        let isBGRA = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA
        if isBGRA, let scaler = resolveMetalScaler(), scaler.scale(from: image, to: dst) {
            if let srgbSpace {
                CVBufferSetAttachment(dst, kCVImageBufferCGColorSpaceKey, srgbSpace, .shouldPropagate)
            }
            return dst
        }
        let input = (isBGRA
            ? CIImage(cvPixelBuffer: image, options: [.colorSpace: NSNull()])
            : CIImage(cvPixelBuffer: image)
        ).clampedToExtent()
        guard let filter = CIFilter(name: "CILanczosScaleTransform") else { return image }
        let scaleY = Double(panel.height) / Double(max(1, srcH))
        let scaleX = Double(panel.width) / Double(max(1, srcW))
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(scaleY, forKey: kCIInputScaleKey)
        filter.setValue(scaleX / max(1e-6, scaleY), forKey: kCIInputAspectRatioKey)
        guard let output = filter.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: panel.width, height: panel.height)) else {
            return image
        }
        ciContext.render(output, to: dst, bounds: CGRect(x: 0, y: 0, width: panel.width, height: panel.height),
                         colorSpace: isBGRA ? nil : srgbSpace)
        if let srgbSpace {
            CVBufferSetAttachment(dst, kCVImageBufferCGColorSpaceKey, srgbSpace, .shouldPropagate)
        }
        return dst
    }

    // `fresh` is a newly captured picture (it replaces one still waiting);
    // nil retries the waiting one.
    private func submitFrame(_ fresh: CapturedPicture?, forceAdmission: Bool) -> SubmitOutcome {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard !stopped, let encoder else { lock.unlock(); return .stopped }
        let inFlight = pacer.inFlightEncodes + pacer.inFlightSends
        if let fresh, frames.hold(fresh, inFlight: inFlight) {
            framesDropped += 1
        }
        guard frames.waiting != nil else { lock.unlock(); return .idle }
        guard frames.hasRoom(inFlight: inFlight) else {
            lock.unlock()
            return .windowFull
        }
        switch pacer.tryAdmit(now: now, transportCanAccept: transport.canAcceptVideo, forceAdmission: forceAdmission) {
        case .busy:
            lock.unlock()
            return .busy
        case .paced(let delay):
            lock.unlock()
            return .paced(delay)
        case .admit:
            break
        }
        guard let next = frames.take() else {
            // Unreachable: the waiting picture was checked under this lock.
            pacer.finishEncode(handoffToSend: false)
            lock.unlock()
            return .idle
        }
        lock.unlock()

        let properties = next.keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let pts = next.picture.pts.isValid ? next.picture.pts : CMClockGetTime(CMClockGetHostTimeClock())
        let frameStart = now
        let encodeImage = scaledBuffer(next.picture.image)
        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: encodeImage, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, output in
            self?.encoded(status: status, sample: output, frameStart: frameStart)
        }
        if status != noErr {
            SenderLog.info("Video encode submit failed: status=\(status)")
            finishEncodeFailure(fatal: true)
        }
        return .submitted
    }

    // A bad frame is skipped and the next frame is forced to a keyframe. Only a
    // run of consecutive failures ends the session, so a single oversized or
    // dropped frame never tears down the stream, and a persistent fault never
    // freezes the picture silently.
    private func handleEncodeError(_ detail: String) {
        lock.lock()
        consecutiveEncodeErrors += 1
        let count = consecutiveEncodeErrors
        lock.unlock()
        SenderLog.info("Video encode/frame error: \(detail) consecutive=\(count)")
        if count >= 3 {
            finishEncodeFailure(fatal: true)
        } else {
            requestKeyframe()
            finishEncodeFailure(fatal: false)
        }
    }

    private func finishEncodeFailure(fatal: Bool) {
        var hasPending = false
        var ended = false
        lock.lock()
        pacer.finishEncode(handoffToSend: false)
        ended = stopped
        if !fatal {
            framesDropped += 1
        }
        hasPending = !ended && !fatal && frames.waiting != nil
        lock.unlock()
        if fatal && !ended {
            transport.stop("Video encoder failed")
        } else if hasPending {
            sampleQueue.async { [weak self] in
                self?.drainPendingFrame(forceAdmission: false)
            }
        }
    }

    private func encoded(status: OSStatus, sample: CMSampleBuffer?, frameStart: TimeInterval) {
        let encodeDone = ProcessInfo.processInfo.systemUptime
        guard status == noErr, let sample else {
            handleEncodeError("status=\(status) sample=\(sample == nil ? "nil" : "present")")
            return
        }
        let encodeMs = max(0.0, (encodeDone - frameStart) * 1000.0)
        var shouldSend = false
        var hasPending = false
        var checkChroma = false
        lock.lock()
        if stopped {
            pacer.finishEncode(handoffToSend: false)
        } else {
            pacer.finishEncode(handoffToSend: true)
            shouldSend = true
            hasPending = frames.waiting != nil
            checkChroma = activeCodec == "hevc" && !loggedHEVCChroma
            if checkChroma { loggedHEVCChroma = true }
        }
        lock.unlock()
        if checkChroma {
            if let format = CMSampleBufferGetFormatDescription(sample), let actual = HEVCChroma.read(format) {
                let wanted: HEVCChroma = panel.codec == "hevc420" ? .yuv420 : .yuv444
                let fallback = wanted == .yuv444 && actual == .yuv420
                let result = fallback ? "; fell back from requested 4:4:4"
                    : actual == wanted ? "" : "; differs from requested \(wanted.label)"
                SenderLog.info("HEVC encoded chroma: \(actual.label)\(result)")
            } else {
                SenderLog.info("HEVC encoded chroma unverified: first sample has no usable hvcC record")
            }
        }
        if hasPending {
            sampleQueue.async { [weak self] in
                self?.drainPendingFrame(forceAdmission: false)
            }
        }
        guard shouldSend else { return }
        // VideoToolbox invokes output callbacks serially in submission order
        // when AllowFrameReordering is false; sendQueue preserves that exact
        // order while freeing the encoder slot immediately for the next frame.
        sendQueue.async { [weak self] in
            self?.deliverEncodedSample(sample, encodeMs: encodeMs, admittedAt: frameStart)
        }
    }

    private func deliverEncodedSample(_ sample: CMSampleBuffer, encodeMs: Double, admittedAt: TimeInterval) {
        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        if alreadyStopped {
            finishSend(failed: false, skipped: false, encodeMs: nil)
            return
        }
        guard let data = annexB(sample) else {
            let blockLen = CMSampleBufferGetDataBuffer(sample).map { CMBlockBufferGetDataLength($0) } ?? -1
            handleSendError("annexB returned nil (blockBytes=\(blockLen), keyframe=\(isKeyframe(sample)))")
            return
        }
        // Counted under the lock together with the send, so the frameShown
        // for this message (transport queue) can never be counted before it.
        let delivered: Bool
        do {
            delivered = try lock.withLock {
                let handedOver = ProcessInfo.processInfo.systemUptime
                let queued = try transport.sendVideo(data)
                if queued { frames.sent(at: handedOver, admittedAt: admittedAt) }
                return queued
            }
        } catch {
            handleSendError("sendVideo threw (\(error), bytes=\(data.count))")
            return
        }
        guard delivered else {
            requestKeyframe()
            finishSend(failed: false, skipped: true, encodeMs: nil)
            return
        }
        finishSend(failed: false, skipped: false, encodeMs: encodeMs)
    }

    private func handleSendError(_ detail: String) {
        lock.lock()
        consecutiveEncodeErrors += 1
        let count = consecutiveEncodeErrors
        lock.unlock()
        SenderLog.info("Video encode/frame error: \(detail) consecutive=\(count)")
        if count >= 3 {
            finishSend(failed: true, skipped: false, encodeMs: nil)
        } else {
            requestKeyframe()
            finishSend(failed: false, skipped: true, encodeMs: nil)
        }
    }

    private func finishSend(failed: Bool, skipped: Bool, encodeMs: Double?) {
        var hasPending = false
        var ended = false
        lock.lock()
        pacer.finishSend()
        ended = stopped
        if skipped {
            framesDropped += 1
        } else if !failed, let encodeMs {
            consecutiveEncodeErrors = 0
            framesEncoded += 1
            totalEncodeMs += encodeMs
        }
        hasPending = !ended && !failed && frames.waiting != nil
        lock.unlock()
        if failed && !ended {
            transport.stop("Video encoder failed")
        } else if hasPending {
            sampleQueue.async { [weak self] in
                self?.drainPendingFrame(forceAdmission: false)
            }
        }
    }

    private func annexB(_ sample: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var sets: [Data] = []
        if isKeyframe(sample), let format = CMSampleBufferGetFormatDescription(sample) {
            if activeCodec == "hevc" {
                var count = 0
                guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr, count >= 3 else { return nil }
                for index in 0..<count {
                    var set: UnsafePointer<UInt8>?
                    var size = 0
                    guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &set, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let set else { return nil }
                    sets.append(Data(bytes: set, count: size))
                }
            } else {
                for index in 0..<2 {
                    var set: UnsafePointer<UInt8>?
                    var size = 0
                    guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &set, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let set else { return nil }
                    sets.append(Data(bytes: set, count: size))
                }
            }
        }
        return AnnexB.fromBlockBuffer(block, parameterSets: sets)
    }

    private func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    func requestKeyframe() { lock.lock(); frames.requestKeyframe(); lock.unlock() }
    func scrollPointScale() -> Double {
        lock.lock()
        let scale = cachedScrollScale
        lock.unlock()
        return scale
    }

    // Must be called on inputQueue.
    func handleInput(_ object: [String: Any]) throws {
        lock.lock()
        let ended = stopped
        let scale = cachedScrollScale
        lock.unlock()
        guard !ended, let input else { return }
        try input.handle(object, scrollScale: scale)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, !self.stopped, !self.resetting, stream === self.stream else { return }
            SenderLog.info("Capture stream interrupted (\(error.localizedDescription)); recovering in place")
            await self.recoverStream()
        }
    }

    // The display goes too, unless it is kept for a receiver that was lost.
    @MainActor
    func stop(_ reason: String) async {
        let stats: (UInt64, UInt64, Double)? = lock.withLock {
            guard !stopped else { return nil }
            stopped = true
            frames.discardWaiting()
            return (framesEncoded, framesDropped, totalEncodeMs)
        }
        guard let (encodedCount, droppedCount, totalMs) = stats else { return }
        transport.onVideoDrained = nil
        modeTask?.cancel(); modeTask = nil
        watchReconfiguration(false)
        inputQueue.sync {
            self.input?.cancel()
            self.input?.detach()
            self.input = nil
        }
        await stopStream()
        quietSampleQueue()
        if let encoder = encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        metalScaler?.flush()
        metalScaler = nil
        metalScalerInitialized = false
        if let scalePool { CVPixelBufferPoolFlush(scalePool, .excessBuffers) }
        scalePool = nil
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        if wakeAssertion != 0 {
            IOPMAssertionRelease(wakeAssertion)
            wakeAssertion = 0
        }
        let avgMs = encodedCount > 0 ? String(format: "%.1f", totalMs / Double(encodedCount)) : "0.0"
        SenderLog.info("Session stats: frames=\(encodedCount) dropped=\(droppedCount) avg_enc=\(avgMs)ms")
        SenderLog.info(reason)
        if let display {
            self.display = nil
            await DisplaySetupGate.shared.run { await ReceiverDisplays.shared.leave(display, lost: keepsDisplay) }
        }
    }

    private func quietSampleQueue() {
        sampleQueue.sync {
            refineTimer?.cancel()
            refineTimer = nil
            sourceCheck?.cancel()
            sourceCheck = nil
            shownRect = nil
        }
    }
}
