// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

// Serializes WindowServer virtual-display creation and display configuration
// transactions across concurrent sessions so two simultaneous connects never
// interleave CGBeginDisplayConfiguration / CGCompleteDisplayConfiguration.
@MainActor
final class DisplaySetupGate {
    static let shared = DisplaySetupGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        while busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return try await operation()
    }
}

// One receiver's virtual display. It can outlive the session that captures it
// (ReceiverDisplays), and the next session of the receiver takes it over.
@available(macOS 14.0, *)
@MainActor
final class ReceiverDisplay {
    let panel: Panel
    let identity: VirtualDisplayIdentity
    let pointSizes: [(Int, Int)]
    private let plan: VirtualCanvasPlan
    private let modes: [CGVirtualDisplayMode]
    private var display: VirtualDisplay?
    private(set) var serial: UInt32?
    // Nil while the display is kept for a receiver that was lost.
    weak var session: CaptureSession?
    fileprivate var leaving: Task<Void, Never>?

    init(panel: Panel, hostID: String?) throws {
        guard let plan = VirtualCanvasSizing.plan(pixelsWide: panel.width, pixelsHigh: panel.height, scale: panel.scale)
        else { throw SenderError("Receiver panel dimensions are unsupported") }
        self.panel = panel
        self.plan = plan
        identity = VirtualDisplayIdentity.derive(from: panel, hostIDOverride: hostID)
        modes = VirtualDisplay.scaledModes(panelWide: panel.width, panelHigh: panel.height,
                                           scale: plan.requested.scale, maxPixelsPerAxis: plan.descriptorMaxPixelsPerAxis)
        pointSizes = modes.map { (Int($0.width), Int($0.height)) }
    }

    var id: CGDirectDisplayID? { display?.displayID }
    var isOnline: Bool { id.map { CGDisplayIsOnline($0) != 0 } ?? false }
    var mode: SavedDisplayMode? {
        guard let id, let mode = CGDisplayCopyDisplayMode(id),
              mode.width > 0, mode.height > 0, mode.pixelWidth > 0, mode.pixelHeight > 0 else { return nil }
        return SavedDisplayMode(pointsWide: mode.width, pointsHigh: mode.height,
                                pixelsWide: mode.pixelWidth, pixelsHigh: mode.pixelHeight)
    }

    func select(_ target: SavedDisplayMode) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let id, let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return }
        let sized = modes.filter { $0.width == target.pointsWide && $0.height == target.pointsHigh }
        guard let match = sized.first(where: { $0.pixelWidth == target.pixelsWide && $0.pixelHeight == target.pixelsHigh })
                ?? sized.first,
              mode != SavedDisplayMode(pointsWide: match.width, pointsHigh: match.height,
                                       pixelsWide: match.pixelWidth, pixelsHigh: match.pixelHeight) else { return }
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let config {
            CGConfigureDisplayWithDisplayMode(config, id, match, nil)
            CGCompleteDisplayConfiguration(config, .forSession)
        }
    }

    // Holding DisplaySetupGate.
    fileprivate func attach(mode preferred: SavedDisplayMode? = nil) async throws {
        do {
            let id = try await create()
            let standard = defaultMode
            var target = preferred ?? DisplayModeDB.shared.lookup(for: panel, allowedPointSizes: pointSizes) ?? standard
            if try await !enter(target), target != standard {
                target = standard
                _ = try await enter(target)
            }
            guard CGDisplayIsInMirrorSet(id) == 0 else {
                throw SenderError("macOS placed the LOCachy display in a mirror set")
            }
            // Accept another valid mode from our advertised list instead of
            // discarding the virtual display and thrashing WindowServer.
            guard let mode, mode.hasPoints(of: target)
                    || pointSizes.contains(where: { $0.0 == mode.pointsWide && $0.1 == mode.pointsHigh }) else {
                throw SenderError("Virtual display did not enter the requested display mode")
            }
            if !mode.hasPoints(of: target) {
                SenderLog.info("Virtual display \(id) settled at \(mode.pointsWide)x\(mode.pointsHigh) (px=\(mode.pixelsWide)x\(mode.pixelsHigh)) instead of \(target.pointsWide)x\(target.pointsHigh); proceeding")
            }
        } catch {
            // Inside the gate, so WindowServer never overlaps teardown with a retry.
            await detach()
            throw error
        }
    }

    private func create() async throws -> CGDirectDisplayID {
        let first = plan.bootstrap
        for probe: UInt32 in 0..<8 {
            try Task.checkCancellation()
            // macOS can refuse an identity whose last display is not gone yet.
            let step = (identity.serialNum &+ probe) & 0x7FFF_FFFF
            let claimed = ActiveDisplayRegistry.shared.claim(preferred: probe == 0 ? identity : VirtualDisplayIdentity(
                name: identity.name, serialNum: step == 0 ? 1 : step,
                productID: 0x4C00 | ((identity.productID &+ probe) & 0x00FF)))
            if let serial { ActiveDisplayRegistry.shared.release(serialNum: serial) }
            serial = claimed.serialNum
            display = VirtualDisplay(
                name: claimed.name, pointsWide: first.pointsWide, pointsHigh: first.pointsHigh,
                scale: first.scale, descriptorMaxPixelsPerAxis: plan.descriptorMaxPixelsPerAxis,
                sizeInMillimeters: VirtualDisplay.syntheticMillimeters(for: modes),
                serialNum: claimed.serialNum, productID: claimed.productID,
                modes: plan.requested == first ? modes : nil)
            if display != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let display else { throw SenderError("CGVirtualDisplay is unavailable or rejected this mode") }
        if plan.requested != first {
            guard await display.resize(pointsWide: plan.requested.pointsWide, pointsHigh: plan.requested.pointsHigh,
                                       scale: plan.requested.scale, modes: modes, movingTo: nil) else {
                throw SenderError("macOS rejected the receiver resolution")
            }
        }
        return display.displayID
    }

    private var defaultMode: SavedDisplayMode {
        func offered(_ wide: Int, _ high: Int) -> Bool { pointSizes.contains { $0.0 == wide && $0.1 == high } }
        func mode(_ wide: Int, _ high: Int, scale: Int) -> SavedDisplayMode {
            SavedDisplayMode(pointsWide: wide, pointsHigh: high, pixelsWide: wide * scale, pixelsHigh: high * scale)
        }
        if panel.scale == 2, min(panel.width, panel.height) >= 1296, offered(panel.width / 2, panel.height / 2) {
            return mode(panel.width / 2, panel.height / 2, scale: 2)
        }
        if offered(panel.width & ~1, panel.height & ~1) { return mode(panel.width & ~1, panel.height & ~1, scale: 1) }
        func distance(_ size: (Int, Int)) -> Int { abs(size.0 - panel.width) + abs(size.1 - panel.height) }
        if let closest = pointSizes.min(by: { distance($0) < distance($1) }) {
            return mode(closest.0, closest.1, scale: panel.scale)
        }
        return SavedDisplayMode(pointsWide: plan.requested.pointsWide, pointsHigh: plan.requested.pointsHigh,
                                pixelsWide: plan.requested.pixelsWide, pixelsHigh: plan.requested.pixelsHigh)
    }

    // True when the display has the target's size in points.
    private func enter(_ target: SavedDisplayMode) async throws -> Bool {
        for _ in 0..<20 {
            try Task.checkCancellation()
            select(target)
            if let mode, mode == target || (mode.hasPoints(of: target) && target.pointsWide == panel.width) { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return mode?.hasPoints(of: target) == true
    }

    // Holding DisplaySetupGate. Returns once WindowServer has let it go.
    fileprivate func detach() async {
        let old = id
        display = nil
        if let serial { ActiveDisplayRegistry.shared.release(serialNum: serial) }
        serial = nil
        guard let old else { return }
        for _ in 0..<30 {
            if CGDisplayIsOnline(old) == 0 { return }
            // Teardown must finish even when called by a cancelled capture start.
            await Task { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
        SenderLog.info("WindowServer did not confirm the old virtual display was offline before the teardown deadline")
    }
}

// The virtual displays there are. Removing one makes macOS move its windows,
// and putting it back moves them again, so the display of a receiver that was
// lost stays for a while: the receiver finds it, and its windows, as it was.
@available(macOS 14.0, *)
@MainActor
final class ReceiverDisplays {
    static let shared = ReceiverDisplays()
    // The patience of the person in front of the Mac, whose windows are on a
    // screen that shows nothing. A lost link takes up to 10 s to be noticed
    // and each path that does not answer another 10 s.
    static let grace: Duration = .seconds(60)
    private var attached: [ReceiverDisplay] = []

    var kept: [ReceiverDisplay] { attached.filter { $0.leaving != nil } }

    // Holding DisplaySetupGate.
    func display(for panel: Panel, hostID: String?) async throws -> ReceiverDisplay {
        if let own = kept.first(where: { $0.panel.isSameReceiver(as: panel) }) {
            own.leaving?.cancel()
            own.leaving = nil
            if own.isOnline, own.mode != nil, own.panel.hasSameDisplay(as: panel) { return own }
            await remove(own)
        }
        let display = try ReceiverDisplay(panel: panel, hostID: hostID)
        try await display.attach()
        attached.append(display)
        return display
    }

    // Holding DisplaySetupGate. The session is over, or the receiver was lost.
    func leave(_ display: ReceiverDisplay, lost: Bool) async {
        display.session = nil
        guard lost, display.isOnline else { await remove(display); return }
        SenderLog.info("Keeping the display of \(display.identity.name) for \(Self.grace.components.seconds) s, until it is back")
        display.leaving = Task { [weak display] in
            try? await Task.sleep(for: Self.grace, clock: .suspending)
            guard !Task.isCancelled, let display else { return }
            await self.letGo(display)
        }
    }

    func letGo(_ display: ReceiverDisplay) async {
        await DisplaySetupGate.shared.run {
            guard display.leaving != nil else { return } // Taken over meanwhile.
            display.leaving = nil
            SenderLog.info("The display of \(display.identity.name) is removed")
            await remove(display)
        }
    }

    private func remove(_ display: ReceiverDisplay) async {
        attached.removeAll { $0 === display }
        await display.detach()
    }

    // Take every display away and attach them together before any capture
    // starts. ScreenCaptureKit can mix virtual displays up after one of them
    // went away (FB17797423), and where a new stream does not help, this does.
    // All windows move, so it is only for that.
    func reset() async {
        // Not cut short when the session that needs it ends.
        await Task { @MainActor in
            await DisplaySetupGate.shared.run {
                let displays = attached.map { ($0, $0.mode) }
                SenderLog.info("Attaching \(displays.count) virtual display(s) again: a capture stays on the wrong one (FB17797423)")
                for (display, _) in displays { await display.session?.pauseForReset() }
                for (display, _) in displays { await display.detach() }
                try? await Task.sleep(for: .milliseconds(150))
                for (display, mode) in displays {
                    do { try await display.attach(mode: mode) } catch {
                        SenderLog.info("Virtual display reset failed for \(display.identity.name): \(error)")
                        attached.removeAll { $0 === display }
                        display.leaving?.cancel()
                        display.leaving = nil
                    }
                }
                for (display, _) in displays { await display.session?.resumeAfterReset() }
            }
        }.value
    }
}
