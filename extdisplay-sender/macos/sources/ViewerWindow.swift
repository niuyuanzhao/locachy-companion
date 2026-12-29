// SPDX-License-Identifier: GPL-3.0-or-later
// The window of a view: the picture, the states in words, the size and the
// person's input. ViewSession decides what is shown and where messages go.
import AppKit
import Carbon

final class ViewerWindow: NSWindow, NSWindowDelegate {
    // Main thread, all of them.
    var onGeometry: (() -> Void)?       // The pixels, the scale or the refresh rate may have changed.
    var onVisible: ((Bool) -> Void)?
    var onFocus: ((Bool) -> Void)?
    var onMove: ((Movements.Movement) -> Void)?
    var onInput: (([String: Any]) -> Void)? // Everything else the person does.
    var onClosed: (() -> Void)?         // By the person.
    var onConnectAgain: (() -> Void)?

    let surface: ViewerSurface
    private let picture: PictureView
    private let overlay = NSStackView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let again = NSButton(title: "Connect again", target: nil, action: nil)
    private let name: String
    private let frameKey: String
    private var keyMonitor: Any?
    private var layoutObserver: NSObjectProtocol?
    private var screenObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private(set) var appeared = false
    private var asleep = false
    private var lastTakesInput = false
    private var inFullScreen = false // From the start of the change to it until the end of the change back.
    private var fullScreenActive = false // True only while fully inside native full screen (Direct-to-Display eligible).
    private var fullScreenKey: String { frameKey + " full screen" }
    private var screenScale = ScreenScale.unscaled(1)
    private var cachedScaleKey: String?
    private var loggedScaleKey: String?

    private lazy var captureMenuItem: NSMenuItem = {
        let item = NSMenuItem(title: "Capture Pointer", action: #selector(toggleCapture(_:)), keyEquivalent: "c")
        item.keyEquivalentModifierMask = [.control, .option, .command]
        return item
    }()
    private lazy var viewMenu: NSMenuItem = {
        let menu = NSMenu(title: "View")
        let full = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.control, .command]
        let size = NSMenuItem(title: "Size…", action: #selector(chooseSize(_:)), keyEquivalent: "")
        for item in [captureMenuItem, full, size] { item.target = self; menu.addItem(item) }
        let item = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }()
    private lazy var editMenu: NSMenuItem = { // For the selectable text of a state.
        let menu = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }()

    init(name: String, frameKey: String) throws {
        surface = try ViewerSurface()
        picture = PictureView(layer: surface.layer)
        self.name = name
        self.frameKey = frameKey
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        tabbingMode = .disallowed
        collectionBehavior = [.fullScreenPrimary]
        backgroundColor = .black
        appearance = NSAppearance(named: .darkAqua)
        delegate = self
        buildContent()
        if !setFrameUsingName(frameKey) { center() }
        picture.layoutSubtreeIfNeeded() // The first request needs the size before the window is seen.
        refreshScreenScale()
        setTitle()
        observe()
    }

    private func buildContent() {
        contentView = picture
        for (label, size, colour) in [(message, 15, NSColor.white), (detail, 11, .lightGray)] as [(NSTextField, CGFloat, NSColor)] {
            label.isSelectable = true
            label.alignment = .center
            label.font = .systemFont(ofSize: size)
            label.textColor = colour
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }
        again.target = self
        again.action = #selector(connectAgain(_:))
        again.keyEquivalent = "\r"
        overlay.setViews([message, detail, again], in: .center)
        overlay.orientation = .vertical
        overlay.spacing = 14
        overlay.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = .black
        overlay.translatesAutoresizingMaskIntoConstraints = false
        // The text wraps instead of keeping the window wide: any size can be asked for.
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            again.setContentCompressionResistancePriority(.defaultLow, for: axis)
            overlay.setClippingResistancePriority(.defaultLow + 1, for: axis)
        }
        picture.onGeometry = { [weak self] in self?.geometryChanged() }
        picture.onMove = { [weak self] in self?.onMove?($0) }
        picture.onInput = { [weak self] in self?.onInput?($0) }
        picture.onCapture = { [weak self] captured in
            self?.captureMenuItem.title = captured ? "Release Pointer" : "Capture Pointer"
            self?.setTitle()
        }
    }

    private func observe() {
        // Before the application looks at the menus, and also the releases that
        // AppKit withholds from views while Command is down.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, event.window === self, self.takesInput else { return event }
            if event.type == .keyDown, !event.isARepeat, self.viewMenu.submenu?.performKeyEquivalent(with: event) == true {
                self.picture.releaseAll() // The combination's modifiers were already sent.
                return nil
            }
            self.picture.key(event)
            return nil
        }
        layoutObserver = NotificationCenter.default.addObserver(
            forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.picture.text = .current() }
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping () -> Void) {
            screenObservers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { _ in body() }))
        }
        on(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.cachedScaleKey = nil
            self?.geometryChanged()
        }
        on(.default, NSApplication.didBecomeActiveNotification) { [weak self] in self?.focusChanged() }
        on(.default, NSApplication.didResignActiveNotification) { [weak self] in self?.focusChanged() }
        let workspace = NSWorkspace.shared.notificationCenter
        on(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in self?.setAsleep(true) }
        on(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in self?.setAsleep(false) }
    }

    // MARK: - What ViewSession asks for

    // For a click the window comes to the front with the keyboard, and the
    // first time in full screen if it was closed so. Without one it only comes
    // to the front, the first time: it takes neither the keyboard nor the
    // screen from what the person is doing.
    func appear(byPerson: Bool) {
        let first = !appeared
        appeared = true
        if byPerson {
            if isMiniaturized { deminiaturize(nil) }
            makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            if first, UserDefaults.standard.bool(forKey: fullScreenKey) { toggleFullScreen(nil) }
        } else if first {
            orderFrontRegardless()
        }
        guard first else { return }
        visibilityChanged()
        geometryChanged() // Its screen is certain only now.
    }

    // Nil: the picture is shown and takes input. Detaching the overlay leaves
    // the opaque CAMetalLayer as the sole layer in the window for Direct-to-Display.
    func setMessage(_ text: String?, detail reason: String? = nil, canConnectAgain: Bool = false) {
        message.stringValue = text ?? ""
        detail.stringValue = reason ?? ""
        detail.isHidden = reason == nil
        again.isHidden = !canConnectAgain
        if text == nil {
            overlay.removeFromSuperview()
        } else if overlay.superview !== picture {
            picture.addSubview(overlay)
            NSLayoutConstraint.activate([
                overlay.leadingAnchor.constraint(equalTo: picture.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: picture.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: picture.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: picture.bottomAnchor)
            ])
        }
        picture.takesInput = text == nil
        if text == nil { makeFirstResponder(picture) }
        focusChanged()
    }

    var softwareDecoding = false { didSet { if softwareDecoding != oldValue { setTitle() } } }
    var soundFailure: String? { didSet { if soundFailure != oldValue { setTitle() } } }
    var capsLockNegotiated: Bool {
        get { picture.keys.capsLockNegotiated }
        set { picture.keys.capsLockNegotiated = newValue }
    }
    func setMotionNegotiated(_ on: Bool) { picture.setCanCapture(on) }
    func setCapsLock(_ on: Bool) { picture.setCapsLock(on) }
    func setRemotePointerLocked(_ locked: Bool) { picture.setRemotePointerLocked(locked) }
    func endInput() {
        picture.takesInput = false
        focusChanged()
        picture.endInput()
    }

    var request: DisplayRequest {
        let pixels = picture.pixelSize
        return DisplayRequest(size: StreamSize(fitting: Int(pixels.width), Int(pixels.height)),
                              scale: screenScale.factor, rate: effectiveScreen?.maximumFramesPerSecond ?? 60).within(limit)
    }

    // The most the other computer encodes. Outside full screen the window grows no larger.
    var limit: StreamLimit? {
        get { picture.limit }
        set {
            guard newValue != picture.limit else { return }
            picture.limit = newValue
            geometryChanged()
        }
    }

    // The size of the stream from now on. The window takes it unless the
    // person is changing the window right now or it fills the screen.
    func setStream(_ size: StreamSize, adapt: Bool) {
        picture.streamSize = size
        guard adapt, !inLiveResize, !inFullScreen else { return }
        let cur = picture.pixelSize
        let currentMatch = screenScale.capped
            ? StreamSize(fitting: Int(cur.width), Int(cur.height)) == size
            : cur == CGSize(width: size.width, height: size.height)
        guard !currentMatch else { return }
        setPixels(size)
    }

    // Closed by the application: no onClosed. A window that never appeared may not report its closing.
    func dismiss() {
        onClosed = nil
        close()
        tearDown()
    }

    // MARK: - Size

    private var effectiveScreen: NSScreen? {
        if let screen { return screen }
        let area: (NSRect) -> CGFloat = { $0.isNull || $0.isEmpty ? 0 : $0.width * $0.height }
        return NSScreen.screens.max(by: { area($0.frame.intersection(frame)) < area($1.frame.intersection(frame)) }) ?? NSScreen.main
    }

    private func refreshScreenScale(force: Bool = false) {
        guard let target = effectiveScreen else {
            cachedScaleKey = nil
            screenScale = .unscaled(backingScaleFactor)
            picture.screenScale = screenScale
            return
        }
        let backing = Double(target.backingScaleFactor)
        let rawID = (target.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let key = "\(rawID):\(Int(target.frame.width))x\(Int(target.frame.height)):\(backing)"
        if !force && key == cachedScaleKey { return }
        cachedScaleKey = key
        let displayID: CGDirectDisplayID = {
            guard rawID != 0 else { return 0 }
            if CGDisplayIsInMirrorSet(rawID) != 0 {
                let primary = CGDisplayMirrorsDisplay(rawID)
                if primary != kCGNullDirectDisplay { return primary }
            }
            return rawID
        }()
        var samples: [DisplayModeSample] = []
        if displayID != 0 {
            let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] {
                samples = modes.map {
                    DisplayModeSample(pointsWidth: $0.width, pointsHeight: $0.height,
                                      pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight, ioFlags: $0.ioFlags)
                }
            }
        }
        let rotation = displayID != 0 ? CGDisplayRotation(displayID) : 0
        let resolved = ScreenScale.resolve(framePoints: target.frame.size, backingScale: backing,
                                           modes: samples, rotationDegrees: rotation)
        screenScale = resolved
        picture.screenScale = resolved
        let logKey = "\(displayID):\(Int(target.frame.width))x\(Int(target.frame.height)):\(backing):\(resolved.panelPixels?.description ?? "none")"
        if logKey != loggedScaleKey {
            loggedScaleKey = logKey
            if resolved.capped, let panel = resolved.panelPixels {
                SenderLog.info("View of \(name): display \(displayID) is \(panel) at \(Int(target.frame.width))x\(Int(target.frame.height)) (\(backing)x backing); using \(String(format: "%.3f", resolved.factor))x physical scale")
            } else if resolved.panelPixels == nil && backing > 1 && displayID != 0 {
                SenderLog.info("View of \(name): display \(displayID) reported no unambiguous native panel mode; using \(backing)x backing scale")
            }
        }
    }

    private func setPixels(_ size: StreamSize) {
        let content = screenScale.contentPoints(for: size)
        var frame = frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: self.frame.minX, y: self.frame.maxY - frame.height) // The title bar stays where it is.
        setFrame(frame, display: true)
    }

    // The other computer's limit came, or changed, or the window is on a screen
    // with more pixels now.
    private var isTooLarge: Bool {
        let pixels = picture.pixelSize
        return !inFullScreen && !inLiveResize && limit?.holds(Int(pixels.width), Int(pixels.height)) == false
    }

    // AppKit ignores contentMaxSize in a window with Auto Layout (NSWindow.h),
    // so the limit is kept where a size comes from: the person's dragging,
    // the zoom button, and for everything else geometryChanged.
    private func withinLimit(_ frame: NSSize) -> NSSize {
        refreshScreenScale()
        guard let limit, !inFullScreen else { return frame }
        let content = NSRect(origin: .zero, size: screenScale.maxContentPoints(for: limit))
        let most = frameRect(forContentRect: content).size
        return NSSize(width: min(frame.width, most.width), height: min(frame.height, most.height))
    }
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize { withinLimit(frameSize) }
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame: NSRect) -> NSRect {
        let size = withinLimit(defaultFrame.size)
        return NSRect(x: defaultFrame.minX, y: defaultFrame.maxY - size.height, width: size.width, height: size.height)
    }

    // AppKit would shrink a window taller than the screen, and with it the
    // picture. Only the title bar has to stay in reach.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        guard let area = (screen ?? self.screen)?.visibleFrame, !inFullScreen else { return frameRect }
        var frame = frameRect
        if frame.maxY > area.maxY { frame.origin.y = area.maxY - frame.height }
        return frame
    }

    @objc private func chooseSize(_ sender: Any?) {
        let current = request.size
        let width = NSTextField(string: "\(current.width)"), height = NSTextField(string: "\(current.height)")
        for field in [width, height] {
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 72).isActive = true
        }
        let row = NSStackView(views: [width, NSTextField(labelWithString: "x"), height, NSTextField(labelWithString: "pixels")])
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        let alert = NSAlert()
        alert.messageText = "Size of \(name)'s screen"
        alert.informativeText = (screenScale.capped
            ? "Sized to this display's physical pixels. Any even width and height will do"
            : "One pixel there is one pixel here. Any even width and height will do")
            + (limit.map { ", up to \($0): \(name)'s GPU encodes no more." } ?? ".")
        alert.addButton(withTitle: "Use")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = row
        alert.window.initialFirstResponder = width
        alert.beginSheetModal(for: self) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                self.setPixels(try StreamSize(typed: width.stringValue, height.stringValue, within: self.limit, of: self.name))
            } catch {
                let refusal = NSAlert()
                refusal.messageText = String(describing: error)
                refusal.beginSheetModal(for: self) { [weak self] _ in self?.chooseSize(nil) }
            }
        }
    }

    // MARK: - Menus

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleCapture(_:)): return picture.canToggleCapture
        case #selector(NSWindow.toggleFullScreen(_:)):
            item.title = inFullScreen ? "Exit Full Screen" : "Enter Full Screen"
            return true
        case #selector(chooseSize(_:)): return !inFullScreen && attachedSheet == nil
        default: return super.validateMenuItem(item)
        }
    }

    @objc private func toggleCapture(_ sender: Any?) { picture.toggleCapture() }
    @objc private func connectAgain(_ sender: Any?) { onConnectAgain?() }

    private func setTitle() {
        let state = [softwareDecoding ? "decoded in software" : nil,
                     soundFailure.map { "no sound: \($0)" },
                     picture.captured ? "press ⌃⌥⌘C to release the pointer" : nil].compactMap { $0 }
        title = ([name] + state).joined(separator: " — ")
    }

    // MARK: - Window events

    var takesInput: Bool {
        keyMonitor != nil && picture.takesInput && isKeyWindow && NSApplication.shared.isActive
            && !picture.sheetOpen && attachedSheet == nil
    }

    private func focusChanged() {
        let on = takesInput
        picture.setWindowActive(on)
        guard on != lastTakesInput else { return }
        lastTakesInput = on
        onFocus?(on)
    }

    private func currentPhaseOffset() -> CGPoint {
        guard screenScale.capped, let target = effectiveScreen else { return .zero }
        let contentScreen = convertToScreen(picture.convert(picture.bounds, to: nil))
        let origin = screenScale.globalBackingOrigin(contentScreenRect: contentScreen, screenFrame: target.frame)
        return screenScale.physicalPhaseOffset(forBackingOrigin: origin)
    }

    private func geometryChanged() {
        refreshScreenScale()
        let direct = fullScreenActive
        picture.layerContentsPlacement = direct ? .scaleAxesIndependently : .topLeft
        surface.resize(screenScale.drawablePixels(for: picture.bounds.size),
                       physical: picture.pixelSize,
                       upscale: screenScale.drawableUpscale,
                       phaseOffset: currentPhaseOffset(),
                       limit: limit,
                       scale: CGFloat(screenScale.backingScale),
                       fullScreen: direct,
                       refresh: effectiveScreen?.minimumRefreshInterval ?? 1 / 60)
        picture.refreshCursor()
        guard isTooLarge else {
            onGeometry?()
            return
        }
        // Asked for only in the size the window keeps. Not inside AppKit's own resizing.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isTooLarge else { return }
            self.setPixels(self.request.size)
        }
    }

    private func setAsleep(_ on: Bool) { asleep = on; visibilityChanged() }
    func visibilityChanged() {
        let visible = occlusionState.contains(.visible) && !asleep
        surface.setVisible(visible)
        onVisible?(visible)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { visibilityChanged() }
    func windowDidChangeScreen(_ notification: Notification) { geometryChanged() }
    func windowWillStartLiveResize(_ notification: Notification) { picture.setLiveResize(true) }
    func windowDidEndLiveResize(_ notification: Notification) {
        geometryChanged()
        picture.setLiveResize(false)
    }
    // Full screen is AppKit's own: the whole screen, on a Mac with a camera
    // housing the part below it, so that no pixel of the stream is behind the
    // camera. What the view really gets is what is asked for.
    func windowWillEnterFullScreen(_ notification: Notification) { inFullScreen = true }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        inFullScreen = false
        fullScreenActive = false
        geometryChanged()
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        fullScreenActive = true
        UserDefaults.standard.set(true, forKey: fullScreenKey)
        geometryChanged()
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        fullScreenActive = false
        geometryChanged()
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        inFullScreen = false
        fullScreenActive = false
        UserDefaults.standard.set(false, forKey: fullScreenKey)
        geometryChanged()
    }
    func windowDidMove(_ notification: Notification) {
        keepFrame()
        if screenScale.capped { surface.setPhaseOffset(currentPhaseOffset()) }
    }
    func windowDidResize(_ notification: Notification) {
        keepFrame()
        if screenScale.capped { surface.setPhaseOffset(currentPhaseOffset()) }
    }
    private func keepFrame() { if !inFullScreen { saveFrame(usingName: frameKey) } }

    func windowDidBecomeKey(_ notification: Notification) {
        picture.focused(true)
        focusChanged()
        guard let menu = NSApplication.shared.mainMenu else { return }
        for item in [editMenu, viewMenu] where item.menu == nil { menu.addItem(item) }
    }
    func windowDidResignKey(_ notification: Notification) {
        focusChanged()
        picture.focused(false)
        removeMenus()
    }
    private func removeMenus() { for item in [editMenu, viewMenu] { item.menu?.removeItem(item) } }
    // A sheet takes input even if the parent stays key. Will-begin can
    // arrive before AppKit sets attachedSheet.
    func windowWillBeginSheet(_ notification: Notification) {
        picture.sheetOpen = true
        focusChanged()
    }
    func windowDidEndSheet(_ notification: Notification) {
        picture.sheetOpen = false
        focusChanged()
    }

    func windowWillClose(_ notification: Notification) {
        tearDown()
        let closed = onClosed
        onClosed = nil
        closed?()
    }

    private func tearDown() {
        guard let keyMonitor else { return } // Done already.
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
        focusChanged()
        onFocus = nil
        picture.focused(false)
        removeMenus()
        if appeared { UserDefaults.standard.set(inFullScreen, forKey: fullScreenKey) } // For the next opening by a click.
        if let layoutObserver { NotificationCenter.default.removeObserver(layoutObserver) }
        for (center, observer) in screenObservers { center.removeObserver(observer) }
        screenObservers = []
        delegate = nil // The end of full screen that follows is not the person's wish for the next time.
    }
}

// The view under the pointer. It draws nothing itself: ViewerSurface owns the layer.
private final class PictureView: NSView {
    var onGeometry: (() -> Void)?
    var onMove: ((Movements.Movement) -> Void)?
    var onInput: (([String: Any]) -> Void)?
    var onCapture: ((Bool) -> Void)?
    var screenScale = ScreenScale.unscaled(1) { didSet { if screenScale != oldValue { refreshCursor() } } }
    var streamSize: StreamSize? { didSet { refreshCursor() } }
    var limit: StreamLimit? { didSet { refreshCursor() } }
    // Whether the window shows a picture; the capture state tracks actual input focus.
    var takesInput = false {
        didSet {
            guard takesInput, !oldValue else { return }
            // It may have been pressed while there was no picture to press it for.
            shownCapsLock = NSEvent.modifierFlags.contains(.capsLock)
            if let remoteCapsLock { setCapsLock(remoteCapsLock) }
        }
    }
    private var captureState = PointerCaptureState()
    var captured: Bool { captureState.captured }
    var canToggleCapture: Bool { captureState.canToggle }
    var keys = WireKeys()
    var text = KeyText.current()

    private var buttons = Set<Int>()
    private var position = CGPoint(x: 0.5, y: 0.5) // The last one sent, 0..1.
    private var cursorHidden = false
    var sheetOpen = false
    // Caps Lock: the other end's state, and this Mac's light, which follows it while the window has the focus.
    private let capsLock = SystemCapsLockAuthority()
    private var remoteCapsLock: Bool?
    private var shownCapsLock = false, ownCapsLock: Bool?

    init(layer: CALayer) {
        super.init(frame: .zero)
        hosted = layer
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layerContentsPlacement = .topLeft
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self))
    }
    required init?(coder: NSCoder) { nil }
    deinit {
        if cursorHidden { NSCursor.unhide() }
    }

    private var hosted: CALayer!
    override func makeBackingLayer() -> CALayer { hosted }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onGeometry?()
    }

    // Whole physical pixels for stream requests and pointer mapping.
    var pixelSize: CGSize { screenScale.pixels(for: bounds.size) }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        onGeometry?()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onGeometry?()
    }

    // MARK: - Pointer

    // The stream draws its own pointer. Hiding the macOS cursor natively avoids
    // a custom cursor image, which can force full-screen Metal layers out of Direct-to-Display.
    private func updateCursorHidden() {
        let want = captured || (captureState.takesInput && !captureState.liveResize && captureState.pointerInside)
        guard want != cursorHidden else { return }
        cursorHidden = want
        if want { NSCursor.hide() } else { NSCursor.unhide() }
    }

    private func isPointerOverPicture(_ windowPoint: NSPoint? = nil) -> Bool {
        guard streamSize != nil, let window else { return false }
        let point = convert(windowPoint ?? window.mouseLocationOutsideOfEventStream, from: nil)
        return shown.contains(point)
    }

    func refreshCursor(windowPoint: NSPoint? = nil) {
        let inside = isPointerOverPicture(windowPoint)
        updateCapture { $0.setPointerInside(inside) }
    }

    override func mouseEntered(with event: NSEvent) {
        refreshCursor(windowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        updateCapture { $0.setPointerInside(false) }
    }

    // The picture on the screen, in drawable pixels, as ViewerSurface draws it.
    private var shownPixels: CGSize { streamSize?.shown(in: pixelSize, limit: limit) ?? .zero }

    // The part of the picture that is in the view, in points.
    private var shown: NSRect {
        let size = screenScale.points(for: shownPixels)
        return NSRect(x: 0, y: bounds.height - size.height, width: size.width, height: size.height).intersection(bounds)
    }

    // Nil outside the picture, except while a button that went down in it is held.
    private func track(_ event: NSEvent) -> CGPoint? {
        guard captureState.takesInput, streamSize != nil else { return nil }
        if captured { return position }
        let point = convert(event.locationInWindow, from: nil)
        let pixel = screenScale.pixelPoint(for: CGPoint(x: point.x, y: bounds.height - point.y))
        guard let found = WirePointer.normalized(pixel, in: shownPixels, clamped: !buttons.isEmpty) else { return nil }
        position = found
        return found
    }

    private func moved(_ event: NSEvent) {
        refreshCursor(windowPoint: event.locationInWindow)
        guard let point = track(event) else { return }
        if captured {
            // In the stream's pixels. Enlarged, one is more than one of the screen's.
            let delta = WirePointer.motion(event)
            let sx = Double(streamSize?.width ?? 0) / shownPixels.width
            let sy = Double(streamSize?.height ?? 0) / shownPixels.height
            if delta != .zero { onMove?(.motion(CGPoint(x: delta.x * sx, y: delta.y * sy))) }
        } else {
            onMove?(.pointer(point))
        }
    }

    private func button(_ event: NSEvent, down: Bool) {
        guard let code = WirePointer.button(event.buttonNumber), down != buttons.contains(code),
              let point = track(event) else { return }
        if down { buttons.insert(code) } else { buttons.remove(code) }
        onInput?(["type": "button", "button": code, "state": down ? 1 : 0, "x": point.x, "y": point.y])
    }

    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseDragged(with event: NSEvent) { moved(event) }
    override func rightMouseDragged(with event: NSEvent) { moved(event) }
    override func otherMouseDragged(with event: NSEvent) { moved(event) }
    override func mouseDown(with event: NSEvent) { button(event, down: true) }
    override func mouseUp(with event: NSEvent) { button(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { button(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { button(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { button(event, down: false) }
    override func scrollWheel(with event: NSEvent) {
        guard let point = track(event) else { return }
        if !captured { onMove?(.pointer(point)) }
        for message in WirePointer.scroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                                          precise: event.hasPreciseScrollingDeltas,
                                          phase: event.phase, momentum: event.momentumPhase) { onInput?(message) }
    }

    func setCanCapture(_ on: Bool) {
        updateCapture(checkPointer: on) { $0.setCanCapture(on) }
    }

    func setRemotePointerLocked(_ locked: Bool) {
        guard locked != captureState.remoteLocked else { return }
        updateCapture(checkPointer: locked) { $0.setRemoteLocked(locked) }
    }

    func setLiveResize(_ on: Bool) {
        updateCapture(checkPointer: !on) { $0.setLiveResize(on) }
    }

    func setWindowActive(_ on: Bool) {
        updateCapture(checkPointer: on) { $0.setTakesInput(on) }
        if !on { releaseAll() }
    }

    func toggleCapture() { updateCapture { $0.toggleManual() } }

    // Only a change in capture applies global cursor effects. Sample before
    // enabling a gate so stale coordinates cannot trap someone in the title bar.
    private func updateCapture(checkPointer: Bool = false, _ change: (inout PointerCaptureState) -> Void) {
        let wasCaptured = captured
        if checkPointer {
            let inside = isPointerOverPicture()
            captureState.setPointerInside(inside)
        }
        change(&captureState)
        let changed = captured != wasCaptured
        if changed {
            if captured, let window {
                // Manual capture can start over the menu; put the pointer over the picture.
                let centre = window.convertPoint(toScreen: convert(NSPoint(x: shown.midX, y: shown.midY), to: nil))
                // Quartz counts down from the top of the first screen.
                CGWarpMouseCursorPosition(CGPoint(x: centre.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - centre.y))
            }
            CGAssociateMouseAndMouseCursorPosition(captured ? 0 : 1)
            // A merged event carries the unaccelerated movement of its last part only.
            NSEvent.isMouseCoalescingEnabled = !captured
            let inside = isPointerOverPicture()
            captureState.setPointerInside(inside)
        }
        updateCursorHidden()
        if changed { onCapture?(captured) }
    }

    // MARK: - Keyboard

    // Keys come through `key` while the picture is shown. One still held when
    // the connection breaks must not beep on until the next one is there.
    override func keyDown(with event: NSEvent) { if !event.isARepeat { super.keyDown(with: event) } }

    func key(_ event: NSEvent) {
        let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), code = CGKeyCode(event.keyCode)
        var messages: [[String: Any]] = []
        switch event.type {
        case .flagsChanged where Int(code) == kVK_CapsLock:
            // Setting this Mac's light arrives here too; only the person's press changes what is shown.
            let on = event.modifierFlags.contains(.capsLock)
            guard on != shownCapsLock else { return }
            shownCapsLock = on
            messages = keys.capsLock(flags: flags, text: text)
        case .flagsChanged: messages = keys.modifier(code, flags: flags, text: text)
        case .keyDown where event.isARepeat: return
        default:
            let type = event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? Int64(LMGetKbdType())
            let iso = KBGetLayoutType(Int16(truncatingIfNeeded: type)) == PhysicalKeyboardLayoutType(kKeyboardISO)
            messages = keys.key(code, down: event.type == .keyDown, flags: flags, iso: iso, text: text)
        }
        for message in messages { onInput?(message) }
    }

    func releaseAll() {
        guard !keys.isEmpty || !buttons.isEmpty else { return }
        keys.releaseAll()
        buttons.removeAll()
        onInput?(["type": "cancel", "scope": "all"])
    }

    func focused(_ on: Bool) {
        if on {
            text = .current()
            shownCapsLock = NSEvent.modifierFlags.contains(.capsLock)
            ownCapsLock = shownCapsLock
            if let remoteCapsLock { setCapsLock(remoteCapsLock) }
        } else {
            returnCapsLock()
            ownCapsLock = nil
        }
    }

    // The view has ended, also because the app quits: the window may keep the
    // focus, but this Mac's light is its own again.
    func endInput() {
        updateCapture {
            $0.endSession()
            $0.setCanCapture(false)
        }
        returnCapsLock()
        remoteCapsLock = nil
    }

    private func returnCapsLock() {
        guard let ownCapsLock, ownCapsLock != shownCapsLock else { return }
        shownCapsLock = ownCapsLock
        _ = capsLock.setState(ownCapsLock)
    }

    // The other end owns Caps Lock, as it does towards a LOCachy receiver.
    func setCapsLock(_ on: Bool) {
        remoteCapsLock = on
        guard ownCapsLock != nil, on != shownCapsLock else { return }
        shownCapsLock = on
        _ = capsLock.setState(on)
    }
}
