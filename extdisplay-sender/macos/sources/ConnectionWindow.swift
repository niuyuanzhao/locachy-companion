// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct PermissionState: Equatable {
    var screenRecording: Bool
    var accessibility: Bool
    var ready: Bool { screenRecording && accessibility }
    var explanation: String {
        let missing = [screenRecording ? nil : "Screen Recording", accessibility ? nil : "Accessibility"].compactMap { $0 }
        return missing.isEmpty ? "Permissions ready" : "Allow " + missing.joined(separator: " and ") + " in System Settings → Privacy & Security."
    }
    static func current() -> PermissionState {
        PermissionState(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted())
    }
}

@available(macOS 14.0, *)
final class ConnectionWindow: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private enum SessionState: Equatable {
        case connecting
        case held(String) // showing
        case starting(String) // display label
        case active(String)
        case releasing

        var action: LobbyCommand? {
            switch self {
            case .held: return .request
            case .starting, .active: return .release
            default: return nil
            }
        }

        var isActive: Bool {
            if case .active = self { return true }
            return false
        }
    }

    private struct ActiveSession {
        enum Link {
            case display(Sender)
            case view(ViewSession)
            case update(UpdateSession)
        }

        let link: Link
        let choice: ReceiverChoice
        let publication: Data?
        var state: SessionState
        // The last period of live frame numbers while active (frameAck receivers).
        var stats: FrameStats? = nil

        var usingStoredCredential: Bool { choice.credential.peer != nil }
        var sender: Sender? {
            if case .display(let sender) = link { return sender }
            return nil
        }
        var view: ViewSession? {
            if case .view(let view) = link { return view }
            return nil
        }
        var update: UpdateSession? {
            if case .update(let session) = link { return session }
            return nil
        }
        var object: AnyObject {
            switch link {
            case .display(let sender): return sender
            case .view(let view): return view
            case .update(let update): return update
            }
        }
        var action: LobbyCommand? { choice.role == .display ? state.action : nil }
    }

    private struct RowItem {
        let key: String
        let choice: ReceiverChoice?
        let storedPeer: StoredPeer?
        let session: ActiveSession?
        let authFailed: Bool
        let lastError: String?
        // An open pairing window; its row has no choice or session.
        var offer: PairingOffer? = nil
        var pairing = false
        // The other direction: the receiver's screen in a window of this Mac.
        var view: ActiveSession? = nil
        var viewChoice: ReceiverChoice? = nil
        var viewError: String? = nil
        // Its window is open without a connection.
        var viewWaits = false
        // To be dialed: its switch is on, or the person asked for it in send mode.
        var viewWanted = false
        var update: UpdateSession? = nil
        var updateChoice: ReceiverChoice? = nil
        var updateError: String? = nil
        var reloading = false

        var menuAction: ReceiverAction {
            ReceiverAction(key: key, sender: session?.sender, command: session?.action, offer: offer)
        }
        var canAct: Bool {
            if offer != nil { return !pairing }
            return session == nil ? choice != nil : session?.action != nil
        }
        var linkLabel: String? { (session?.choice ?? choice ?? updateChoice)?.rank.label ?? offer?.rank.label }
        // "Show NAME's screen": in send mode for this opening of the mode, else the remembered switch.
        var showsScreen: Bool { inSendMode ? viewWanted : storedPeer?.showsScreen == true }
        var playsSound: Bool { storedPeer?.playsSound != false }
        // The receiver offers its screen to this Mac now.
        var canView: Bool { view != nil || viewChoice != nil }
        var inSendMode: Bool { (view?.choice ?? viewChoice)?.asksNow == true }
        // The cable's session code leads to nothing the person here could do.
        var isPairing: Bool { (session?.choice ?? choice)?.role == .pairing }
        var isOnline: Bool { session != nil || choice != nil || offer != nil || canView || viewWaits || updateChoice != nil }
        // Sessions first, then what is there, then what is away.
        var order: Int { session != nil || view != nil || update != nil ? 0 : (isOnline ? 1 : 2) }

        var updateStatus: String {
            if reloading { return ReloadRedial.detail }
            if updateChoice == nil { return "—" }
            if let state = update?.readyState { return state.phaseLabel }
            if updateError != nil { return "Unavailable" }
            return "Connecting…"
        }

        var updateAction: UpdateAction? {
            guard updateChoice != nil, !reloading, let state = update?.readyState else { return nil }
            if state.phase == .trustNeeded { return .trust }
            if state.phase == .choicesNeeded { return .choices }
            if state.canCancel { return .cancel }
            if state.phase == .reconnectToApply && state.canReload { return .reload }
            return state.canStartUpdate ? .update : nil
        }

        var canShowOutput: Bool { update?.readyState?.canLog == true }

        var canRestartConnection: Bool {
            updateChoice != nil && !reloading && update?.readyState?.canReload == true
        }
    }

    private enum UpdateAction {
        case update, cancel, reload, trust, choices, check

        var title: String {
            switch self {
            case .update: return "Update"
            case .cancel: return "Cancel Update"
            case .reload: return "Reconnect to Apply"
            case .trust: return "Trust Details…"
            case .choices: return "Choices…"
            case .check: return "Check for Updates"
            }
        }
    }

    private struct UpdateTarget {
        let key: String
        let session: UpdateSession
        let action: UpdateAction
    }

    private struct ReceiverAction {
        let key: String
        let sender: Sender?
        let command: LobbyCommand?
        var offer: PairingOffer? = nil

        var title: String {
            if let offer { return "Pair with \(offer.receiverName)…" }
            switch command {
            case .request?: return "Show here"
            case .release?: return "Disconnect this display"
            case .rememberName?, nil: return "Connect"
            }
        }
    }

    private let watcher = LinkWatcher()
    private let discovery = ReceiverDiscovery()
    private let peerStore = PeerStore.shared
    private var window: NSWindow!
    private let status = NSTextField(wrappingLabelWithString: "Looking for LOCachy receivers on cable and network…")
    private let permissions = NSTextField(wrappingLabelWithString: "")
    private let tableView = NSTableView()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let pairButton = NSButton(title: "Pair…", target: nil, action: nil)
    private let forgetButton = NSButton(title: "Forget", target: nil, action: nil)
    private let retryButton = NSButton(title: "Rescan", target: nil, action: nil)
    private let updateButton = NSButton(title: "Update", target: nil, action: nil)
    private let outputButton = NSButton(title: "Show Output", target: nil, action: nil)
    private let updateAllButton = NSButton(title: "Update All", target: nil, action: nil)
    private let viewSwitch = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let soundSwitch = NSButton(checkboxWithTitle: "Sound", target: nil, action: nil)
    private let recording = NSButton(title: "Allow Screen Recording…", target: nil, action: nil)
    private let accessibility = NSButton(title: "Allow Accessibility…", target: nil, action: nil)

    private var advertisements: [ResolvedReceiver] = []
    private var storedPeers: [StoredPeer] = []
    private var choices: [ReceiverChoice] = []
    private var pairingOffers: [PairingOffer] = []
    // One pairing by code at a time; the last error per open window.
    private var pairingClient: (key: String, client: CodePairingClient)?
    private var pairingErrors: [String: String] = [:]
    // A paired window's old advertisement lingers until the receiver re-advertises.
    private var pairedOffers = Set<String>()
    private var notice: (text: String, isError: Bool)?
    private var noticeClear: DispatchWorkItem?
    // Session key -> host ID for receivers that remembered this Mac over a
    // session-code cable connection. Cable first: while that connection lives,
    // their LAN offer waits.
    private var rememberedOverCable: [String: String] = [:]
    // By ReceiverChoice.sessionKey: a receiver can be this Mac's display and
    // show its own screen here at the same time.
    private var sessions: [String: ActiveSession] = [:]
    private var displays: [ActiveSession] { sessions.values.filter { $0.choice.role == .display } }
    private var activeDisplays: Int { displays.filter { $0.state.isActive }.count }
    private var receiverCount: Int { Set(choices.map(\.peerKey)).count }
    private var dialPolicy = DialPolicy()
    private var sendModes = SendModes()
    // Views without a connection. The next dial takes their window over. One
    // that no click opened stays unseen until there is a picture (isOpen).
    private var endedViews: [String: ViewSession] = [:]
    private var updateOutputs: [String: UpdateOutputWindow] = [:]
    // A worse-ranked connection being left for a better-ranked endpoint of the
    // same receiver; the receiver closes it once the new one authenticates.
    // It is not a second candidate and cannot schedule a redial.
    private var handoff: [String: ActiveSession] = [:]
    private var pendingHello: [String: () -> Void] = [:]
    private var rows: [RowItem] = []
    private var selectedKey: String?
    private var lastAutoTried: [String: ReceiverChoice] = [:]
    private var authFailedKeys = Set<String>()
    private var displayAuthFailures: Set<String> {
        authFailedKeys.subtracting(storedPeers.map { ReceiverChoice.updateKey(ReceiverChoice.pairedKey($0.hostID)) })
    }
    private var authFailedCode: [String: String] = [:]
    private var knownDisplayLabels: [String: String] = [:]
    private var sessionErrors: [String: String] = [:]
    private var lobbyRedials: [String: ReceiverSession.Redial] = [:]
    // A notice from one update connection applies to every role of that host.
    private var reloadRedials: [String: ReloadRedial] = [:]
    private var reconnectBackoff = ReconnectBackoff()
    private var retryWorkItems: [String: DispatchWorkItem] = [:]
    private var immediateRetryCause: [String: String] = [:]
    // Endpoints whose path did not answer; their receiver is dialed on another endpoint.
    private var unreachable = UnreachableEndpoints()
    private var unreachableExpiry: DispatchWorkItem?
    private var lastLinks: [CableLink] = []
    private var lastLanLinks: [ReceiverLink] = []
    private var lastActivePorts = Set<String>()
    private var lastActiveConnections = Set<UInt64>()
    private var lastMultiPeerDiagnostic = ""
    private static let linkLossConfirmDelay: TimeInterval = 0.5
    private var linkLossSince: TimeInterval?
    private var linkLossConfirmWork: DispatchWorkItem?
    private var linkMessage = ""
    private var problem: String?
    private var discoveryErrorIsPolicy = false
    private var lastPermissionsReady = PermissionState.current().ready
    private var userOpenedWindow = false
    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()
    private var terminating = false
    private var terminateReplied = false
    private var didResetTCC = false
    private var permissionTimer: Timer?
    private var signals: [DispatchSourceSignal] = []
    private var peerChangeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The notification carries no credential or trust decision. Read the
        // validated store, including edits made by the CLI while we are running.
        peerChangeObserver = DistributedNotificationCenter.default().addObserver(
            forName: PeerStore.changeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reloadStoredPeers()
        }
        storedPeers = peerStore.all()
        buildWindow()
        buildStatusItem()
        watcher.onChange = { [weak self] snapshot in
            self?.handleLinkSnapshot(snapshot)
        }
        discovery.onChange = { [weak self] advertisements in
            guard let self else { return }
            self.advertisements = advertisements
            if !advertisements.isEmpty {
                // Resolved advertisements prove Local Network access works again.
                self.discoveryErrorIsPolicy = false
                self.problem = nil
            }
            self.rematchAdvertisements()
        }
        discovery.onError = { [weak self] message, isPolicy in
            guard let self else { return }
            SenderLog.info(message)
            if isPolicy {
                // Discovery retries a denial periodically; bring the window up only
                // when the denial first appears, not on every retry.
                if !self.discoveryErrorIsPolicy { self.showSetupWindow() }
                self.discoveryErrorIsPolicy = true
                self.problem = message
                self.render()
            } else if !self.discoveryErrorIsPolicy && self.sessions.isEmpty && self.choices.isEmpty {
                self.problem = message
                self.render()
            }
        }
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApplication.shared.terminate(nil) }
            source.resume(); signals.append(source)
        }
        watcher.start()
        refreshPermissions()
        window.center()
        if !PermissionState.current().ready {
            showSetupWindow()
        }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let state = PermissionState.current()
            let becameReady = state.ready && !self.lastPermissionsReady
            self.lastPermissionsReady = state.ready
            self.refreshPermissions()
            if becameReady {
                if !self.discoveryErrorIsPolicy { self.problem = nil }
                self.cancelAllRetries()
                self.reconnectBackoff.resetAll()
                self.immediateRetryCause.removeAll()
                self.lastAutoTried.removeAll()
                self.autoConnectEligible()
            }
            if state.ready, !self.userOpenedWindow, self.window.isVisible, self.problem == nil, self.displayAuthFailures.isEmpty {
                self.window.orderOut(nil)
                self.leaveDock()
            }
        }
    }

    private func handleLinkSnapshot(_ snapshot: LinkSnapshot) {
        linkMessage = snapshot.lanLinks.isEmpty ? snapshot.message : "Looking for paired LOCachy receivers on the network…"
        let lostSessions = sessions.filter { _, session in
            let link = session.choice.link
            return link.kind == .cable && snapshot.complete && !snapshot.undetermined.contains(link.name)
                && !snapshot.links.contains { $0.receiverLink == link }
        }.keys
        let losing = !lostSessions.isEmpty || lastLinks.contains(where: snapshot.isLost)
            || (snapshot.isCertain && !lastActivePorts.isSubset(of: snapshot.activePorts))
        if losing {
            // Like the receiver's carrier re-check, a loss counts only when an
            // inspection at least linkLossConfirmDelay after the first still shows
            // it, so a one-sample IOLinkStatus dip neither ends sessions nor clears
            // latches. A real unplug still ends sessions within about a second.
            let now = ProcessInfo.processInfo.systemUptime
            guard let since = linkLossSince, now - since >= Self.linkLossConfirmDelay else {
                if linkLossSince == nil { linkLossSince = now }
                if linkLossConfirmWork == nil {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.linkLossConfirmWork = nil
                        self.watcher.refresh()
                    }
                    linkLossConfirmWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.linkLossConfirmDelay, execute: work)
                }
                render()
                return
            }
            linkLossSince = nil
            linkLossConfirmWork?.cancel()
            linkLossConfirmWork = nil
        } else if snapshot.isCertain {
            linkLossSince = nil
            linkLossConfirmWork?.cancel()
            linkLossConfirmWork = nil
        }
        for key in lostSessions { stopSession(key, reason: "Thunderbolt link disconnected", returns: true) }
        if !snapshot.links.isEmpty && !discoveryErrorIsPolicy {
            problem = nil
        }
        guard snapshot.complete else {
            // getifaddrs or IOKit failed: keep existing links, discovery and latches.
            render()
            return
        }

        // Links this check could not establish (e.g. an unreadable bridge, or a
        // standalone port while some bridge is unreadable) keep their last known
        // state so a transient query failure never drops sessions or latches.
        let keptLinks = lastLinks.filter { !snapshot.determines($0) && !snapshot.links.contains($0) }
        let effectiveLinks = (snapshot.links + keptLinks).sorted { $0.name < $1.name }
        let addedPorts = snapshot.activePorts.subtracting(lastActivePorts)
        let addedConnections = snapshot.activeConnections.subtracting(lastActiveConnections)
        let linksChanged = effectiveLinks != lastLinks
        let topologyAdded = !addedPorts.isEmpty || !addedConnections.isEmpty
        let peersChanged = snapshot.isCertain
            ? snapshot.activePorts != lastActivePorts || snapshot.activeConnections != lastActiveConnections
            : topologyAdded
        // Any change of Thunderbolt peers, cable links or LAN links may revive a
        // path that did not answer. Discovery below re-routes at once.
        if peersChanged || linksChanged || snapshot.lanLinks != lastLanLinks {
            unreachable.removeAll()
            scheduleUnreachableExpiry()
        }
        lastLinks = effectiveLinks
        lastLanLinks = snapshot.lanLinks
        if snapshot.isCertain {
            lastActivePorts = snapshot.activePorts
            lastActiveConnections = snapshot.activeConnections
        } else {
            lastActivePorts.formUnion(snapshot.activePorts)
            lastActiveConnections.formUnion(snapshot.activeConnections)
        }
        sendModes.checked(linksUp: Set((effectiveLinks.map(\.receiverLink) + snapshot.lanLinks).map(\.index)))
        closeUnwantedViews()

        let multiPeerSummary = snapshot.multiPeerPorts
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key):active=\($0.value.active),inactive=\($0.value.inactive)" }
            .joined(separator: " ")
        if multiPeerSummary != lastMultiPeerDiagnostic {
            lastMultiPeerDiagnostic = multiPeerSummary
            if !multiPeerSummary.isEmpty {
                SenderLog.info("Multiple ThunderboltIP peers sharing one port (\(multiPeerSummary)); connect hosts to separate Mac Thunderbolt ports if traffic stalls")
            }
        }

        if topologyAdded || (linksChanged && !effectiveLinks.isEmpty) {
            for choice in choices where choice.link.kind == .cable && sessions[choice.sessionKey] == nil {
                resetRetry(for: choice.sessionKey)
            }
        }
        // Keep resolved offers on unaffected interfaces, including LAN, while
        // re-issuing browse for extra peers on an already active cable bridge.
        discovery.update(effectiveLinks.map(\.receiverLink) + snapshot.lanLinks, refresh: topologyAdded || linksChanged)
        render()
    }

    private func publication(of choice: ReceiverChoice) -> Data? {
        advertisements.first { $0.name == choice.name && $0.link == choice.link && $0.address == choice.address }?.advertisement.nonce
    }

    private func rematchAdvertisements() {
        let previous = Dictionary(uniqueKeysWithValues: choices.map { ($0.sessionKey, $0) })
        let offered = advertisements.flatMap { receiver in
            SessionRole.allCases.compactMap { receiver.choice(matching: storedPeers, role: $0, remembered: rememberedOverCable) }
        }
        let matched = offered.filter { choice in
            reloadRedials[choice.sessionKey]?.isFresh(publication(of: choice)) != false
        }
        let now = ProcessInfo.processInfo.systemUptime
        // A mark ends with its endpoint's advertisement or after the longest backoff.
        if unreachable.prune(advertised: Set(matched.map(\.endpointKey)), now: now) { scheduleUnreachableExpiry() }
        let isUnreachable = { (choice: ReceiverChoice) in self.unreachable.contains(choice.endpointKey, now: now) }
        let preferred = ReceiverRouting.preferred(matched, skipping: isUnreachable)
        let connected = preferred.filter { sessions[$0.sessionKey] != nil }
        let idle = preferred.filter { sessions[$0.sessionKey] == nil }
        // Keep the display/view cap separate: update-only connections must not crowd out displays.
        let visible = connected.filter { $0.role != .update }.count
        choices = connected + Array(idle.filter { $0.role != .update }.prefix(max(0, 2 * PeerStore.maxPeers - visible)))
            + idle.filter { $0.role == .update }
        let presentKeys = Set(choices.map { $0.sessionKey })
        let viewOffers = offered.filter { $0.role == .view }
        for key in dialPolicy.update(offered) { resetRetry(for: key) }
        // A program that reloaded itself is a new opening: what was shown goes on.
        for choice in matched where choice.role == .view && reloadRedials[choice.sessionKey] != nil {
            dialPolicy.ask(choice.sessionKey, offers: matched)
        }
        if sendModes.update(viewOffers) { watcher.refresh() }
        closeUnwantedViews()

        // Pairing state lives as long as the window's advertisement does; one
        // offer per receiver, at its best-ranked endpoint.
        let openWindows = ReceiverRouting.preferred(advertisements.compactMap { $0.pairingOffer(matching: storedPeers) })
        let openKeys = Set(openWindows.map(\.key))
        pairedOffers.formIntersection(openKeys)
        pairingErrors = pairingErrors.filter { openKeys.contains($0.key) }
        pairingOffers = openWindows.filter { !pairedOffers.contains($0.key) }

        // Only transient backoff is per path; authentication refusals stay latched per receiver.
        // A receiver whose every endpoint is unreachable keeps backing off on the best one.
        for choice in choices where previous[choice.sessionKey]?.rank != choice.rank && !isUnreachable(choice) {
            resetRetry(for: choice.sessionKey)
        }
        for key in Array(lastAutoTried.keys) where !presentKeys.contains(key) && sessions[key] == nil {
            resetRetry(for: key)
        }
        for key in Array(sessionErrors.keys) where !presentKeys.contains(key) && sessions[key] == nil {
            sessionErrors.removeValue(forKey: key)
        }
        let offeredKeys = Set(matched.map(\.sessionKey))
        for (key, redial) in reloadRedials where sessions[key] == nil && !offeredKeys.contains(key) {
            // Once this broker is back, do not wait forever for a role it no longer offers.
            let peerKey = rememberedOverCable[key].map(ReceiverChoice.pairedKey) ?? storedPeers.map {
                ReceiverChoice.pairedKey($0.hostID)
            }.first { key == $0 || key == ReceiverChoice.viewKey($0) || key == ReceiverChoice.updateKey($0) }
            guard let peerKey, matched.contains(where: { $0.peerKey == peerKey && redial.isFresh(publication(of: $0)) }) else { continue }
            reloadRedials.removeValue(forKey: key)
        }
        for key in Array(lobbyRedials.keys) where !presentKeys.contains(key) && sessions[key] == nil {
            lobbyRedials.removeValue(forKey: key)
        }
        for key in Array(retryWorkItems.keys) where !presentKeys.contains(key) && sessions[key] == nil {
            resetRetry(for: key)
        }

        // Session codes and their instances are ephemeral. Keep the rejection
        // only while the same code is still advertised or that session is ending.
        for (key, failedCode) in authFailedCode where sessions[key] == nil {
            if !choices.contains(where: { $0.sessionKey == key && $0.credential.code == failedCode }) {
                authFailedCode.removeValue(forKey: key)
                authFailedKeys.remove(key)
            }
        }
        // Do not finish a pending dial with stale credentials or a replaced
        // endpoint. An established session survives link advertisements moving,
        // but a new session code under the same instance supersedes the old code.
        for (key, session) in sessions {
            guard reloadRedials[key] == nil else { continue } // Its old socket is already closing.
            let choice = session.choice
            let offered = matched.filter { $0.sessionKey == key && $0.link.kind == choice.link.kind }
            if session.state == .connecting {
                let stillAdvertised = !offered.isEmpty || advertisements.contains {
                    $0.name == choice.name && $0.link == choice.link
                }
                if stillAdvertised && !offered.contains(choice) {
                    stopSession(key, reason: "Receiver advertisement updated", returns: true)
                }
            } else if !session.usingStoredCredential, !offered.isEmpty,
                      !offered.contains(where: { $0.credential == choice.credential }) {
                stopSession(key, reason: "Receiver advertisement updated", returns: true)
            } else if case .held = session.state, ReceiverRouting.isPairedNow(choice, matched),
                      choice.role == .pairing || rememberedOverCable[key] == nil {
                // The receiver would go on listing this Mac as a new one. A
                // display that was remembered on this connection carries on.
                stopSession(key, reason: "Pairing credential updated", returns: true)
            }
        }

        // A view may have stayed where it was until its better path changed.
        for choice in choices where previous[choice.sessionKey] != choice || choice.role == .view {
            moveToBetterEndpoint(choice)
        }
        rebuildRows()
        autoConnectEligible()
        leaveDock()
    }

    // In the order of EndpointRank: when a better-ranked endpoint of a connected
    // receiver appears, the connection moves there. A worse one is dialed only
    // after the better one is gone, or does not answer, and its connection has
    // ended. ReceiverRouting.shouldMove knows about endpoints that did not answer.
    private func moveToBetterEndpoint(_ choice: ReceiverChoice) {
        let key = choice.sessionKey
        guard !terminating, !authFailedKeys.contains(key), reloadRedials[key] == nil, handoff[key] == nil,
              let current = sessions[key],
              ReceiverRouting.shouldMove(current.choice, to: choice, unreachable: unreachable,
                                         now: ProcessInfo.processInfo.systemUptime) else { return }
        // Do not race two handshakes, nor hold two slots while nothing is shown:
        // a receiver counts them as two hosts to choose from. Normal teardown
        // redials the preferred endpoint. A view always moves that way: its
        // window waits for the next connection.
        var redials = current.state == .connecting || current.view != nil || current.update != nil
        if case .held = current.state { redials = true }
        if redials {
            stopSession(key, reason: "Receiver advertisement updated", returns: true)
            return
        }
        if current.state == .releasing { return } // The receiver still needs to see the release.
        // Leave the old connection open for the receiver's replaced frame. Keep
        // it out of the primary slot so the existing dial guards still apply.
        handoff[key] = current
        sessions.removeValue(forKey: key)
        startSession(for: choice)
        if sessions[key] == nil {
            // Keep the existing connection if opening the better one fails locally.
            sessions[key] = handoff.removeValue(forKey: key)
        }
    }

    private func showSetupWindow() {
        NSApplication.shared.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func showUserWindow(_ selected: NSWindow? = nil) {
        if selected == nil { userOpenedWindow = true }
        NSApplication.shared.setActivationPolicy(.regular)
        (selected ?? window).makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    // Stay in the Dock while any user window is open, even between connections.
    private func leaveDock(closing: Bool = false) {
        guard closing || !(window.isVisible || window.isMiniaturized),
              NSApplication.shared.activationPolicy() != .accessory,
              updateOutputs.isEmpty,
              !endedViews.values.contains(where: { $0.isOpen }),
              !sessions.values.contains(where: { $0.view?.isOpen == true }) else { return }
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        item.menu = statusMenu
        statusItem = item
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let activeCount = activeDisplays
        let symbolName = activeCount >= 2 ? "display.2" : "display"
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "LOCachy Extended Display") {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = activeCount > 0 ? "LOCachy (\(activeCount))" : "LOCachy"
        }
        if let notice {
            button.toolTip = "LOCachy Extended Display — \(notice.text)"
        } else if activeCount > 0 {
            let noun = activeCount == 1 ? "display" : "displays"
            button.toolTip = "LOCachy Extended Display — \(activeCount) \(noun) connected"
        } else if let lobby = firstLobbyStatus {
            button.toolTip = lobby
        } else if !displays.isEmpty {
            button.toolTip = "LOCachy Extended Display — Connecting…"
        } else if !choices.isEmpty {
            button.toolTip = "LOCachy Extended Display — \(receiverCount) receiver\(receiverCount == 1 ? "" : "s") available"
        } else {
            button.toolTip = "LOCachy Extended Display — Looking for receivers on cable and network"
        }
    }

    private func displayName(for row: RowItem) -> String {
        if let offer = row.offer { return "\(offer.receiverName) (not verified)" }
        let activeLabel: String?
        switch row.session?.state {
        case .active(let label)?, .starting(let label)?: activeLabel = label
        default: activeLabel = nil
        }
        let remembered = knownDisplayLabels[row.key]
        return ReceiverDisplayName.preferred(
            activeLabel: activeLabel,
            rememberedLabel: remembered,
            storedName: row.storedPeer?.displayName,
            advertisedName: row.choice?.name,
            fallbackKey: row.key
        )
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        menu.removeAllItems()

        let activeCount = activeDisplays
        let headerTitle: String
        if let problem {
            headerTitle = problem
        } else if let notice {
            headerTitle = notice.text
        } else if activeCount > 0 {
            let noun = activeCount == 1 ? "display" : "displays"
            headerTitle = "\(activeCount) \(noun) connected"
        } else if rows.contains(where: { lobbyStatus($0) != nil }) {
            headerTitle = "LOCachy Extended Display"
        } else if !displays.isEmpty {
            headerTitle = "Connecting…"
        } else if !choices.isEmpty {
            headerTitle = "\(receiverCount) receiver\(receiverCount == 1 ? "" : "s") available"
        } else {
            headerTitle = "Looking for receivers on cable and network…"
        }
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        let onlineRows = rows.filter { $0.isOnline }
        for row in onlineRows {
            let name = displayName(for: row)
            let updateStatus = row.updateStatus == "—" ? "" : " · \(row.updateStatus)"
            let item = NSMenuItem(title: "\(name): \(rowStatusText(row))\(updateStatus)", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: name)
            submenu.autoenablesItems = false
            if (row.session != nil || row.choice != nil || row.offer != nil) && !row.isPairing {
                let action = NSMenuItem(title: row.menuAction.title, action: #selector(menuReceiverAction(_:)), keyEquivalent: "")
                action.target = self
                action.representedObject = row.menuAction
                action.isEnabled = row.canAct
                submenu.addItem(action)
            }
            if let peer = row.storedPeer {
                if submenu.numberOfItems > 0 { submenu.addItem(NSMenuItem.separator()) }
                let show = NSMenuItem(title: "Show \(name)'s screen", action: #selector(menuViewPressed(_:)), keyEquivalent: "")
                show.target = self
                show.representedObject = peer.hostID
                show.state = row.showsScreen ? .on : .off
                submenu.addItem(show)
                let sound = NSMenuItem(title: "Sound", action: #selector(menuSoundPressed(_:)), keyEquivalent: "")
                sound.target = self
                sound.representedObject = peer.hostID
                sound.state = row.playsSound ? .on : .off
                submenu.addItem(sound)
            }
            if let session = row.update {
                var blockers = ""
                if let state = session.readyState, state.phase == .restartNeeded || state.phase == .appliedLive {
                    blockers = state.formattedBlockers
                }
                var actions: [(String, UpdateAction)] = []
                if let action = row.updateAction {
                    actions.append((action.title, action))
                    if action == .update { actions.append((UpdateAction.check.title, .check)) }
                }
                if row.canRestartConnection && row.updateAction != .reload {
                    actions.append(("Restart Connection", .reload))
                }
                if submenu.numberOfItems > 0 {
                    submenu.addItem(.separator())
                }
                if !blockers.isEmpty {
                    let waiting = NSMenuItem(title: "Waiting for: \(blockers)", action: nil, keyEquivalent: "")
                    waiting.isEnabled = false
                    submenu.addItem(waiting)
                }
                for (title, action) in actions {
                    let item = NSMenuItem(title: title, action: #selector(menuUpdatePressed(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = UpdateTarget(key: row.key, session: session, action: action)
                    submenu.addItem(item)
                }
                let output = NSMenuItem(title: "Show Update Output", action: #selector(menuShowOutputPressed(_:)), keyEquivalent: "")
                output.target = self
                output.representedObject = row.key
                output.isEnabled = row.canShowOutput
                submenu.addItem(output)
            }
            item.submenu = submenu
            menu.addItem(item)
        }
        if sessions.values.filter({ $0.action == .release }).count >= 2 {
            let allItem = NSMenuItem(title: "Disconnect All Displays", action: #selector(menuDisconnectAllPressed), keyEquivalent: "")
            allItem.target = self
            menu.addItem(allItem)
        }

        for display in ReceiverDisplays.shared.kept {
            let item = NSMenuItem(title: "Remove the lost display \(display.identity.name)", action: #selector(menuRemoveDisplay(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = display
            menu.addItem(item)
        }

        if readyUpdates.count >= 2 {
            let item = NSMenuItem(title: "Update All Hosts", action: #selector(updateAllPressed), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !onlineRows.isEmpty { menu.addItem(NSMenuItem.separator()) }

        let showItem = NSMenuItem(title: "Show Window…", action: #selector(menuShowWindowPressed), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let pairItem = NSMenuItem(title: "Pair Receiver Token…", action: #selector(pairPressed), keyEquivalent: "")
        pairItem.target = self
        menu.addItem(pairItem)

        let rescanItem = NSMenuItem(title: "Rescan", action: #selector(retryPressed), keyEquivalent: "")
        rescanItem.target = self
        menu.addItem(rescanItem)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "Quit LOCachy Extended Display", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 490),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "LOCachy Extended Display"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false

        let title = NSTextField(labelWithString: "LOCachy Extended Display")
        title.font = .boldSystemFont(ofSize: 19)
        let note = NSTextField(wrappingLabelWithString: "Connects to LOCachy receivers over Thunderbolt/USB4 or, for paired receivers, on the local network. For the same receiver, a cable takes priority over a wired network, and a wired network over a wireless one. The screen of a paired receiver that allows it can also be shown in a window here.")
        note.textColor = .secondaryLabelColor

        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("receiver"))
        nameColumn.title = "Receiver"
        nameColumn.width = 250
        let stateColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("state"))
        stateColumn.title = "Status"
        stateColumn.width = 320
        let updateColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("update"))
        updateColumn.title = "Update"
        updateColumn.width = 156
        tableView.addTableColumn(nameColumn)
        tableView.addTableColumn(stateColumn)
        tableView.addTableColumn(updateColumn)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = false
        tableView.rowHeight = 24

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        connectButton.target = self; connectButton.action = #selector(connectPressed)
        connectButton.keyEquivalent = "\r"
        pairButton.target = self; pairButton.action = #selector(pairPressed)
        forgetButton.target = self; forgetButton.action = #selector(forgetPressed)
        retryButton.target = self; retryButton.action = #selector(retryPressed)
        updateButton.target = self; updateButton.action = #selector(updatePressed)
        outputButton.target = self; outputButton.action = #selector(showOutputPressed)
        updateAllButton.target = self; updateAllButton.action = #selector(updateAllPressed)
        recording.target = self; recording.action = #selector(recordingPressed)
        accessibility.target = self; accessibility.action = #selector(accessibilityPressed)
        viewSwitch.target = self; viewSwitch.action = #selector(viewSwitchPressed)
        soundSwitch.target = self; soundSwitch.action = #selector(soundSwitchPressed)
        let localNetwork = NSButton(title: "Local Network settings…", target: self, action: #selector(networkPressed))

        let permissionButtons = NSStackView(views: [recording, accessibility, localNetwork])
        permissionButtons.orientation = .horizontal
        permissionButtons.spacing = 8

        let actions = NSStackView(views: [connectButton, pairButton, forgetButton, retryButton, updateButton, outputButton, updateAllButton])
        actions.orientation = .horizontal
        actions.spacing = 8

        let view = NSStackView(views: [viewSwitch, soundSwitch])
        view.orientation = .horizontal
        view.spacing = 16

        let stack = NSStackView(views: [title, note, status, scroll, permissions, permissionButtons, view, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        guard let content = window.contentView else { return }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -22),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 150),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            permissions.widthAnchor.constraint(equalTo: stack.widthAnchor),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Pair Receiver Token…", action: #selector(pairPressed), keyEquivalent: "p")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit LOCachy Extended Display", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApplication.shared.mainMenu = menu
        rebuildRows()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshPermissions()
        // There is no API to observe a Local Network grant (TN3179): coming back
        // from System Settings retries discovery at once instead of at the next
        // periodic retry.
        if discoveryErrorIsPolicy { discovery.restart() }
    }
    func windowDidBecomeKey(_ notification: Notification) { refreshPermissions() }
    func windowWillClose(_ notification: Notification) {
        userOpenedWindow = false
        if !terminating { leaveDock(closing: true) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showUserWindow()
        }
        return true
    }

    func applicationShouldTerminate(_ application: NSApplication) -> NSApplication.TerminateReply {
        if let observer = peerChangeObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            peerChangeObserver = nil
        }
        permissionTimer?.invalidate()
        permissionTimer = nil
        linkLossConfirmWork?.cancel()
        linkLossConfirmWork = nil
        pairingClient?.client.cancel()
        pairingClient = nil
        cancelAllRetries()
        terminating = true
        for output in Array(updateOutputs.values) { output.close() }
        if sessions.isEmpty && handoff.isEmpty {
            discovery.stop()
            watcher.stop()
            InputCoordinator.shared.shutdown()
            return .terminateNow
        }
        for key in sessions.keys { stopSession(key, reason: "Stopped by the Mac") }
        for session in handoff.values { session.sender?.stop() }
        // Safety timeout: reply even if a session never reports its end.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.replyToTerminate()
        }
        return .terminateLater
    }

    private func replyToTerminate() {
        guard !terminateReplied else { return }
        terminateReplied = true
        InputCoordinator.shared.shutdown()
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }

    // MARK: - Table Data Source & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < rows.count else { return nil }
        let item = rows[row]
        let id = tableColumn?.identifier ?? NSUserInterfaceItemIdentifier("cell")
        let cell: NSTextField
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField {
            cell = reused
        } else {
            cell = NSTextField(labelWithString: "")
            cell.identifier = id
            cell.lineBreakMode = .byTruncatingTail
        }
        cell.toolTip = nil
        if id.rawValue == "receiver" {
            let name = displayName(for: item)
            cell.stringValue = item.isOnline ? name : "\(name) (offline)"
            cell.textColor = item.isOnline ? .labelColor : .secondaryLabelColor
        } else if id.rawValue == "update" {
            let state = item.update?.readyState
            cell.stringValue = item.updateStatus
            cell.textColor = state?.phase == .failed ? .systemRed : .secondaryLabelColor
            var details = [item.updateError, state?.summary].compactMap { $0 }.filter { !$0.isEmpty }
            if let state {
                if !state.detail.isEmpty && state.detail != state.blockers { details.append(state.detail) }
                if state.locked { details.append("The receiver is locked.") }
                if !state.stalePrograms.isEmpty { details.append("Programs still using old files: \(state.stalePrograms)") }
                if !state.restartWhy.isEmpty { details.append("Restart reason: \(state.restartWhy)") }
                if !state.kernel.isEmpty { details.append("Kernel: \(state.kernel)") }
                if !state.method.isEmpty {
                    let how = state.methodReason.isEmpty ? state.method : "\(state.method) (\(state.methodReason))"
                    details.append("Restart method: \(how)")
                }
                let blockers = state.formattedBlockers
                if !blockers.isEmpty { details.append("Waiting for: \(blockers)") }
            }
            cell.toolTip = details.isEmpty ? nil : details.joined(separator: "\n")
        } else {
            cell.stringValue = rowStatusText(item)
            if item.authFailed || item.lastError != nil || item.viewError != nil {
                cell.textColor = .systemRed
            } else if let state = item.session?.state, case .active = state {
                cell.textColor = .systemGreen
            } else {
                cell.textColor = .secondaryLabelColor
            }
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let idx = tableView.selectedRow
        selectedKey = (idx >= 0 && idx < rows.count) ? rows[idx].key : nil
        render()
    }

    private func lobbyStatus(_ row: RowItem) -> String? {
        switch row.session?.state {
        case .held(let showing)?:
            if row.isPairing { return "in send mode, not paired — accept this Mac there to see its screen" }
            return showing.isEmpty ? "waiting to be chosen" : "showing \(showing)"
        case .connecting?, nil:
            if reloadRedials[row.key] != nil { return ReloadRedial.detail }
            guard !row.authFailed, row.lastError == nil else { return nil }
            return lobbyRedials[row.key]?.detail
        default: return nil
        }
    }

    private var firstLobbyStatus: String? {
        for row in rows {
            if let lobby = lobbyStatus(row) { return "\(displayName(for: row)): \(lobby)" }
        }
        return nil
    }

    private func rowStatusText(_ item: RowItem) -> String {
        let text = sessionStatusText(item)
        let display = item.linkLabel.map { "\($0) — \(text)" } ?? text
        return viewStatusText(item).map { "\(display); \($0)" } ?? display
    }

    private func viewStatusText(_ item: RowItem) -> String? {
        guard item.canView || item.viewWanted else { return nil }
        if reloadRedials[ReceiverChoice.viewKey(item.key)] != nil { return ReloadRedial.detail }
        let text = item.view?.view?.words(reason: item.viewError) ?? item.viewError
            ?? (item.viewWanted ? "waiting for its screen" : "can show its screen")
        return (item.view?.choice ?? item.viewChoice).map { "\(text) (\($0.rank.label))" } ?? text
    }

    private func sessionStatusText(_ item: RowItem) -> String {
        if let offer = item.offer {
            if item.pairing { return "Pairing… confirm this Mac on \(offer.receiverName)" }
            return item.lastError ?? "Open for pairing"
        }
        if let lobby = lobbyStatus(item) { return lobby }
        if let session = item.session {
            switch session.state {
            case .connecting:
                return session.usingStoredCredential ? "Connecting (paired)…" : "Connecting…"
            case .held: return "Waiting to be chosen"
            case .starting: return "Starting display…"
            case .releasing: return "Disconnecting…"
            case .active(let label):
                let active = session.usingStoredCredential ? "Active — \(label) (paired)" : "Active — \(label)"
                return session.stats.map { "\(active) — \($0.summary)" } ?? active
            }
        }
        if let error = item.lastError { return error }
        if item.authFailed { return "Authentication refused — check both versions or re-pair" }
        if item.choice != nil {
            if item.storedPeer != nil {
                return "Paired — discovered"
            }
            return "Discovered"
        }
        if item.inSendMode { return "Paired — in send mode, no extended display" }
        return item.canView || item.updateChoice != nil ? "Paired" : "Paired (not connected)"
    }

    private func rebuildRows() {
        var byKey: [String: RowItem] = [:]
        let pairedRows = Dictionary(uniqueKeysWithValues: storedPeers.map { (ReceiverChoice.pairedKey($0.hostID), $0) })

        // Active sessions first
        for (key, session) in sessions where session.choice.role == .display || session.choice.role == .pairing {
            byKey[key] = RowItem(
                key: key,
                choice: choices.first(where: { $0.sessionKey == key }) ?? session.choice,
                storedPeer: pairedRows[key],
                session: session,
                authFailed: false,
                lastError: nil
            )
        }
        // Discovered receivers
        for choice in choices where choice.role == .display || choice.role == .pairing {
            let key = choice.sessionKey
            guard byKey[key] == nil else { continue }
            byKey[key] = RowItem(
                key: key,
                choice: choice,
                storedPeer: choice.credential.peer,
                session: nil,
                authFailed: authFailedKeys.contains(key),
                lastError: sessionErrors[key]
            )
        }
        // Offline stored peers so user can inspect or forget them
        for (key, peer) in pairedRows where byKey[key] == nil {
            byKey[key] = RowItem(
                key: key,
                choice: nil,
                storedPeer: peer,
                session: nil,
                authFailed: authFailedKeys.contains(key),
                lastError: nil
            )
        }
        // Their screens; only a paired receiver shows one.
        for key in pairedRows.keys {
            let viewKey = ReceiverChoice.viewKey(key)
            byKey[key]?.view = sessions[viewKey]
            let offer = choices.first { $0.sessionKey == viewKey }
            byKey[key]?.viewChoice = offer
            byKey[key]?.viewError = wantsView(viewKey) ? sessionErrors[viewKey] : nil
            byKey[key]?.viewWaits = endedViews[viewKey]?.isOpen == true
            byKey[key]?.viewWanted = offer.map { dialPolicy.wants($0, switchedOn: showsScreen(viewKey)) }
                ?? (sessions[viewKey] != nil || endedViews[viewKey] != nil || (!sendModes.asks(viewKey) && showsScreen(viewKey)))
            let updateKey = ReceiverChoice.updateKey(key)
            byKey[key]?.update = sessions[updateKey]?.update
            byKey[key]?.updateChoice = choices.first { $0.sessionKey == updateKey }
            byKey[key]?.updateError = authFailedKeys.contains(updateKey)
                ? "Authentication refused — check both versions or re-pair" : sessionErrors[updateKey]
            byKey[key]?.reloading = reloadRedials[updateKey] != nil || sessions[updateKey]?.update?.reloading == true
        }
        // Open pairing windows of receivers that hold no credential of ours
        for offer in pairingOffers where byKey[offer.key] == nil {
            byKey[offer.key] = RowItem(
                key: offer.key,
                choice: nil,
                storedPeer: nil,
                session: nil,
                authFailed: false,
                lastError: pairingErrors[offer.key],
                offer: offer,
                pairing: pairingClient?.key == offer.key
            )
        }

        rows = byKey.values.sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            let lName = displayName(for: lhs)
            let rName = displayName(for: rhs)
            if lName != rName { return lName < rName }
            return lhs.key < rhs.key
        }

        if let current = selectedKey, !rows.contains(where: { $0.key == current }) {
            selectedKey = nil
        }
        if selectedKey == nil, rows.count == 1 {
            selectedKey = rows[0].key
        }
        if window != nil {
            tableView.reloadData()
            if let current = selectedKey, let idx = rows.firstIndex(where: { $0.key == current }) {
                tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
        }
        render()
    }

    private func refreshPermissions() {
        guard window != nil else { return }
        let state = PermissionState.current()
        permissions.stringValue = state.explanation
        recording.isEnabled = !state.screenRecording
        accessibility.isEnabled = !state.accessibility
        render()
    }

    private func render() {
        guard window != nil else { return }
        let activeCount = activeDisplays
        let connectingCount = displays.filter {
            switch $0.state {
            case .connecting, .starting: return true
            default: return false
            }
        }.count

        if let problem {
            status.stringValue = problem
            status.textColor = .systemRed
        } else if let notice {
            status.stringValue = notice.text
            status.textColor = notice.isError ? .systemRed : .labelColor
        } else if !displayAuthFailures.isEmpty {
            status.stringValue = displayAuthFailures.contains(where: { authFailedCode[$0] == nil })
                ? "A paired receiver refused the connection. Check that both ends are up to date, or click Pair… to re-pair."
                : "A receiver refused its cable session. Check that both ends are up to date and try again."
            status.textColor = .systemRed
        } else if activeCount > 0 {
            let noun = activeCount == 1 ? "display" : "displays"
            let extra = connectingCount > 0 ? " (\(connectingCount) connecting…)" : ""
            status.stringValue = "\(activeCount) \(noun) connected\(extra). Arrangement and scaling are in System Settings → Displays."
            status.textColor = .labelColor
        } else if let lobby = firstLobbyStatus {
            status.stringValue = lobby
            status.textColor = .labelColor
        } else if let offer = pairingOffers.first(where: { $0.key == pairingClient?.key }) {
            status.stringValue = "Pairing with \(offer.receiverName)… confirm this Mac on the receiver."
            status.textColor = .labelColor
        } else if connectingCount > 0 {
            status.stringValue = "Connecting to \(connectingCount) LOCachy receiver\(connectingCount == 1 ? "" : "s")…"
            status.textColor = .labelColor
        } else if choices.isEmpty, let offer = pairingOffers.first {
            status.stringValue = "\(offer.receiverName) (not verified) is open for pairing. Select it and click Pair with \(offer.receiverName)…"
            status.textColor = .labelColor
        } else if choices.isEmpty {
            status.stringValue = linkMessage.isEmpty ? "Looking for LOCachy receivers on cable and network…" : linkMessage
            status.textColor = .labelColor
        } else {
            status.stringValue = "\(receiverCount) receiver\(receiverCount == 1 ? "" : "s") found."
            status.textColor = .labelColor
        }

        let selectedRow = selectedKey.flatMap { key in rows.first(where: { $0.key == key }) }
        if let row = selectedRow {
            connectButton.title = row.menuAction.title
            connectButton.isEnabled = row.canAct
            forgetButton.isEnabled = row.storedPeer != nil
        } else {
            connectButton.title = "Connect"
            connectButton.isEnabled = false
            forgetButton.isEnabled = false
        }
        let viewed = selectedRow?.storedPeer == nil ? nil : selectedRow
        viewSwitch.title = viewed.map { "Show \(displayName(for: $0))'s screen" } ?? "Show a paired receiver's screen"
        viewSwitch.state = viewed?.showsScreen == true ? .on : .off
        viewSwitch.isEnabled = viewed != nil
        soundSwitch.state = viewed?.playsSound == true ? .on : .off
        soundSwitch.isEnabled = viewed != nil
        pairButton.isEnabled = true
        retryButton.isEnabled = true
        let updateAction = selectedRow?.updateAction
        updateButton.title = updateAction?.title ?? "Update"
        updateButton.isEnabled = updateAction != nil
        outputButton.isEnabled = selectedRow?.canShowOutput == true
        updateAllButton.isEnabled = readyUpdates.count >= 2
        for row in rows {
            updateOutputs[row.key]?.subtitle = row.updateStatus
        }
        updateStatusItem()
    }

    // MARK: - Auto-connect & Session Management

    private func stopSession(_ key: String, reason: String, returns: Bool = false) {
        switch sessions[key]?.link {
        case .display(let sender)?: sender.stop(reason, returns: returns)
        case .view(let view)?: view.end(reason)
        case .update(let update)?: update.stop(reason)
        case nil: break
        }
    }

    private func cancelRetry(for key: String) {
        retryWorkItems.removeValue(forKey: key)?.cancel()
    }

    private func resetRetry(for key: String) {
        cancelRetry(for: key)
        reconnectBackoff.reset(for: key)
        immediateRetryCause.removeValue(forKey: key)
        lastAutoTried.removeValue(forKey: key)
    }

    private func cancelAllRetries() {
        for item in retryWorkItems.values { item.cancel() }
        retryWorkItems.removeAll()
    }

    private func scheduleRetry(for key: String, delay: TimeInterval) {
        cancelRetry(for: key)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.terminating else { return }
            self.retryWorkItems.removeValue(forKey: key)
            guard self.sessions[key] == nil, !self.authFailedKeys.contains(key) else { return }
            self.lastAutoTried.removeValue(forKey: key)
            self.autoConnectEligible()
        }
        retryWorkItems[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, delay), execute: work)
    }

    // The endpoint's path did not answer: mark it, and when the same receiver
    // has an endpoint that is not marked, dial the next-ranked one at once.
    // Otherwise the backoff the caller recorded retries the best endpoint.
    private func fallBack(from failed: ReceiverChoice) {
        let key = failed.sessionKey
        let now = ProcessInfo.processInfo.systemUptime
        unreachable.mark(failed.endpointKey, now: now)
        scheduleUnreachableExpiry()
        // A changed rank resets the backoff and dials; a kept handoff stays primary.
        rematchAdvertisements()
        guard !authFailedKeys.contains(key), let next = choices.first(where: { $0.sessionKey == key }),
              !unreachable.contains(next.endpointKey, now: now) else { return }
        let path = failed.rank.label.prefix(1).uppercased() + failed.rank.label.dropFirst()
        SenderLog.info("\(path) path to \(receiverName(failed)) on \(failed.link.name) did not answer; using the \(next.rank.label) on \(next.link.name)")
        if sessions[key] == nil, lastAutoTried[key] != next {
            // Not dialed yet: an endpoint of the same rank kept the recorded backoff.
            resetRetry(for: key)
            autoConnectEligible()
        }
    }

    private func receiverName(_ choice: ReceiverChoice) -> String {
        ReceiverDisplayName.preferred(activeLabel: nil, rememberedLabel: knownDisplayLabels[choice.peerKey],
                                      storedName: choice.credential.peer?.displayName,
                                      advertisedName: choice.name, fallbackKey: choice.peerKey)
    }

    // When the next mark lapses, re-route; the normal better-endpoint move applies.
    private func scheduleUnreachableExpiry() {
        unreachableExpiry?.cancel()
        unreachableExpiry = nil
        guard let expiry = unreachable.nextExpiry else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.terminating else { return }
            self.rematchAdvertisements()
            self.scheduleUnreachableExpiry()
        }
        unreachableExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, expiry - ProcessInfo.processInfo.systemUptime), execute: work)
    }

    private func autoConnectEligible() {
        guard !terminating else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for choice in choices {
            let key = choice.sessionKey
            guard sessions[key] == nil,
                  !sessions.values.contains(where: { $0.choice.id == choice.id }) else { continue }
            if choice.role == .display, choice.link.kind == .lan, let hostID = choice.credential.peer?.hostID,
               rememberedOverCable.contains(where: { $0.value == hostID && sessions[$0.key] != nil }) { continue }
            let decision = dialPolicy.decide(choice, switchedOn: showsScreen(key), refused: authFailedKeys.contains(key),
                                             backoff: reconnectBackoff, now: now)
            let reload = reloadRedials[key]?.decide(publication: publication(of: choice), now: now)
            switch decision == .now ? reload ?? .now : decision {
            case .no: continue
            case .after(let delay):
                if retryWorkItems[key] == nil { scheduleRetry(for: key, delay: delay) }
            case .now:
                guard lastAutoTried[key] != choice else { continue }
                lastAutoTried[key] = choice
                startSession(for: choice)
            }
        }
    }

    private func startSession(for choice: ReceiverChoice, byPerson: Bool = false) {
        let key = choice.sessionKey
        guard sessions[key] == nil, !sessions.values.contains(where: { $0.choice.id == choice.id }),
              reloadRedials[key]?.isFresh(publication(of: choice)) != false else { return }
        // A parked connection is only allowed during its move to a better-ranked endpoint.
        guard ReceiverRouting.canDial(choice, beside: handoff[key]?.choice),
              !handoff.values.contains(where: { $0.choice.id == choice.id }) else { return }
        cancelRetry(for: key)
        if choice.role == .display, !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        do {
            // Both kinds of session enforce LinkInterfaces.require immediately before dialing.
            let endpoint = try ReceiverEndpoint(host: choice.address, port: choice.port,
                                                interface: choice.link.name, kind: choice.link.kind)
            guard endpoint.interfaceIndex == choice.link.index else {
                throw SenderError("The \(choice.link.kind.label) interface changed.")
            }
            if choice.role == .update {
                guard let peer = choice.credential.peer else { return }
                begin(.update(try makeUpdate(for: choice, peer: peer, endpoint: endpoint)), for: choice)
                return
            }
            if choice.role == .view, let peer = choice.credential.peer {
                begin(.view(try makeView(for: choice, peer: peer, endpoint: endpoint)), for: choice, byPerson: byPerson)
                return
            }
            let sender: Sender
            switch choice.credential {
            case .paired(let peer):
                sender = try Sender(endpoint: endpoint, peer: peer)
            case .session(let code):
                var key = try PeerStore.decodePSK(code)
                defer { key.resetBytes(in: 0..<key.count) }
                sender = try Sender(endpoint: endpoint, key: key, role: choice.role)
            }

            sender.onHeld = { [weak self, weak sender] showing in
                if let self, let sender, self.handoff[key]?.sender === sender {
                    self.handoff[key]?.state = .held(showing)
                }
                guard let self, let sender, self.sessions[key]?.sender === sender else { return }
                self.sessions[key]?.state = .held(showing)
                self.established(key)
                self.rebuildRows()
            }
            sender.isReplaced = { [weak self, weak sender] in
                guard let self, let sender else { return false }
                return self.handoff[key]?.sender === sender
            }
            if handoff[key] != nil {
                sender.deliverHello = { [weak self, weak sender] deliver in
                    guard let self, let sender, !self.terminating, self.sessions[key]?.sender === sender else { return }
                    if self.handoff[key] != nil {
                        // The receiver may send this hello before the old connection's
                        // replaced frame arrives. Only the old sender's onEnd opens this gate.
                        self.pendingHello[key] = deliver
                    } else {
                        deliver()
                    }
                }
            }
            sender.onStarting = { [weak self, weak sender] panel in
                if let self, let sender, self.handoff[key]?.sender === sender {
                    self.handoff[key]?.state = .starting(panel.displayLabel)
                }
                guard let self, let sender, self.sessions[key]?.sender === sender else { return }
                self.sessions[key]?.state = .starting(panel.displayLabel)
                self.sessions[key]?.stats = nil
                self.knownDisplayLabels[key] = panel.displayLabel
                self.established(key)
                self.rebuildRows()
            }
            sender.onStats = { [weak self, weak sender] stats in
                guard let self, let sender, let current = self.sessions[key], current.sender === sender,
                      current.state.isActive else { return }
                self.sessions[key]?.stats = stats
                self.rebuildRows()
            }
            sender.onActive = { [weak self, weak sender] panel in
                if let self, let sender, let parked = self.handoff[key], parked.sender === sender, case .starting = parked.state {
                    self.handoff[key]?.state = .active(panel.displayLabel)
                }
                guard let self, let sender, let active = self.sessions[key],
                      active.sender === sender, case .starting = active.state else { return }
                self.sessions[key]?.state = .active(panel.displayLabel)
                if let peer = active.choice.credential.peer {
                    self.peerStore.touchLastUsed(hostID: peer.hostID, displayName: panel.displayLabel)
                }
                self.rebuildRows()
                if !self.userOpenedWindow && self.displayAuthFailures.isEmpty && PermissionState.current().ready {
                    self.window.orderOut(nil)
                    self.leaveDock()
                }
            }
            sender.onReleasing = { [weak self, weak sender] in
                if let self, let sender, self.handoff[key]?.sender === sender {
                    self.handoff[key]?.state = .releasing
                }
                guard let self, let sender, self.sessions[key]?.sender === sender else { return }
                self.sessions[key]?.state = .releasing
                self.rebuildRows()
            }
            sender.onRemembered = { [weak self] result in
                guard let self else { return }
                if choice.link.kind == .cable { self.rememberedOverCable[key] = result.hostID }
                self.store(result, notice: "Remembered by \(result.name)")
                // In send mode this connection has done its work: the screen is
                // shown on one that is dialed as a paired computer.
                if choice.role == .pairing, self.storedPeers.contains(where: { $0.hostID == result.hostID }) {
                    self.stopSession(key, reason: "Pairing credential updated")
                }
            }
            sender.onEnd = { [weak self, weak sender] reason, _, authFailed, redial in
                guard let self, let sender else { return }
                self.ended(for: key, session: sender, reason: reason, authFailed: authFailed, redial: redial)
            }
            begin(.display(sender), for: choice)
        } catch {
            let detail = String(describing: error)
            SenderLog.info("Session start failed for \(key): \(detail)")
            sessionErrors[key] = detail
            rebuildRows()
            // Never leave lastAutoTried latched when startSession throws before
            // inserting sessions[key]: schedule a backed-off retry and refresh link state.
            if !terminating && !authFailedKeys.contains(key) {
                let delay = reconnectBackoff.recordFailure(for: key, now: ProcessInfo.processInfo.systemUptime)
                scheduleRetry(for: key, delay: delay)
                watcher.refresh()
            }
        }
    }

    private func begin(_ link: ActiveSession.Link, for choice: ReceiverChoice, byPerson: Bool = false) {
        let key = choice.sessionKey
        sessions[key] = ActiveSession(link: link, choice: choice, publication: publication(of: choice), state: .connecting)
        if choice.role != .view || byPerson { sessionErrors.removeValue(forKey: key) }
        if choice.role != .update && !discoveryErrorIsPolicy { problem = nil }
        rebuildRows()
        switch link {
        case .display(let sender): sender.run()
        case .view(let view):
            endedViews.removeValue(forKey: key)
            if byPerson { NSApplication.shared.setActivationPolicy(.regular) }
            view.start(byPerson: byPerson)
        case .update(let update): update.start()
        }
    }

    private func makeUpdate(for choice: ReceiverChoice, peer: StoredPeer, endpoint: ReceiverEndpoint) throws -> UpdateSession {
        let key = choice.sessionKey
        let update = try UpdateSession(endpoint: endpoint, peer: peer)
        update.onState = { [weak self, weak update] _ in
            guard let self, let update, self.sessions[key]?.update === update else { return }
            self.sessions[key]?.state = .active("")
            self.established(key)
            if self.updateOutputs[choice.peerKey] != nil { update.follow(true) }
            self.rebuildRows()
        }
        update.onLog = { [weak self, weak update] start, text in
            guard let self, let update, self.sessions[key]?.update === update else { return }
            self.updateOutputs[choice.peerKey]?.append(start: start, text: text)
        }
        update.onReloading = { [weak self, weak update] in
            guard let self, let update, self.sessions[key]?.update === update else { return }
            self.expectReload(for: choice)
        }
        update.onEnd = { [weak self, weak update] reason, authFailed, refusal, redial in
            guard let self, let update else { return }
            self.ended(for: key, session: update, reason: reason, authFailed: authFailed,
                       updateRefusal: refusal, expectedReload: redial == .reload)
        }
        return update
    }

    private func expectReload(for choice: ReceiverChoice) {
        let peerKey = choice.peerKey
        let peerSessions = sessions.values.filter {
            $0.choice.peerKey == peerKey || (rememberedOverCable[$0.choice.peerKey].map(ReceiverChoice.pairedKey) == peerKey)
        }
        let peerChoices = choices.filter { $0.peerKey == peerKey }
        let keys = Set(peerSessions.map(\.choice.sessionKey)).union(peerChoices.filter {
            dialPolicy.wants($0, switchedOn: showsScreen($0.sessionKey)) && !authFailedKeys.contains($0.sessionKey)
        }.map(\.sessionKey))
        // Use both the last resolved offers and the offers actually dialed; a
        // goodbye may already have removed either link of the departing broker.
        let previous = Set(peerSessions.compactMap(\.publication)).union(advertisements.filter {
            choice.credential.peer?.matches($0.advertisement) == true
        }.map(\.advertisement.nonce))
        let redial = ReloadRedial(previousPublications: previous, noticedAt: ProcessInfo.processInfo.systemUptime)
        for key in keys {
            reloadRedials[key] = redial
            resetRetry(for: key)
            lobbyRedials.removeValue(forKey: key)
            sessionErrors.removeValue(forKey: key)
            handoff[key]?.sender?.stop(ReloadRedial.detail, returns: true)
            if key != choice.sessionKey { stopSession(key, reason: ReloadRedial.detail, returns: true) }
        }
        // Keep resolving on the same interfaces. No polling during a reload.
        rematchAdvertisements()
    }

    private func makeView(for choice: ReceiverChoice, peer: StoredPeer, endpoint: ReceiverEndpoint) throws -> ViewSession {
        let key = choice.sessionKey, name = receiverName(choice)
        let view = try ViewSession(endpoint: endpoint, peer: peer, name: name)
        view.playsSound = storedPeers.first { $0.hostID == peer.hostID }?.playsSound != false
        view.onConnectAgain = { [weak self] in self?.openView(key) }
        view.onDismissed = { [weak self] in
            // The switch stays on: the view is dialed on, unseen.
            self?.endedViews.removeValue(forKey: key)
            self?.leaveDock()
            self?.rebuildRows()
        }
        view.onState = { [weak self, weak view] state in
            guard let self, let current = self.sessions[key], current.view === view else { return }
            switch state {
            case .connecting: self.sessions[key]?.state = .connecting
            case .held(let showing): self.sessions[key]?.state = .held(showing)
            case .waiting: self.sessions[key]?.state = .starting("")
            case .showing, .locked: self.sessions[key]?.state = .active("")
            case .ended: return // onEnd follows.
            }
            if state.works, !current.state.isActive {
                NSApplication.shared.setActivationPolicy(.regular)
                self.established(key)
                self.peerStore.touchLastUsed(hostID: peer.hostID)
            }
            if state.isElsewhere { self.leaveDock() }
            self.rebuildRows()
        }
        view.onEnd = { [weak self, weak view] reason, authFailed, byPerson in
            // Never inside end() or close(): the sessions may be walked right then.
            DispatchQueue.main.async {
                guard let self, let view else { return }
                self.ended(for: key, session: view, reason: reason, authFailed: authFailed, byPerson: byPerson)
            }
        }
        return view
    }

    private func established(_ key: String) {
        // A surviving LAN slot's held update cannot clear a cable auth refusal.
        guard !authFailedKeys.contains(key), reloadRedials[key]?.isFresh(sessions[key]?.publication) != false else { return }
        reloadRedials.removeValue(forKey: key)
        lobbyRedials.removeValue(forKey: key)
        reconnectBackoff.reset(for: key)
        immediateRetryCause.removeValue(forKey: key)
        sessionErrors.removeValue(forKey: key)
        authFailedKeys.remove(key)
        authFailedCode.removeValue(forKey: key)
        if sessions[key]?.choice.role != .update {
            discoveryErrorIsPolicy = false
            problem = nil
        }
    }

    private func resetStaleScreenCaptureTCC() {
        guard !didResetTCC else { return }
        didResetTCC = true
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        proc.arguments = ["reset", "ScreenCapture", "org.locachy.extdisplay.sender"]
        try? proc.run()
        proc.waitUntilExit()
    }

    private func ended(for key: String, session: AnyObject, reason: String, authFailed: Bool,
                       redial: ReceiverSession.Redial? = nil, byPerson: Bool = false,
                       updateRefusal: UpdateRefusal? = nil, expectedReload: Bool = false) {
        if handoff[key]?.object === session {
            handoff.removeValue(forKey: key)
            let deliver = pendingHello.removeValue(forKey: key)
            // Receiver retired its old slot. Do not redial it or publish the
            // same Mac as a replacement host. onEnd follows capture teardown.
            if !terminating {
                deliver?()
                // An even better endpoint that appeared during this move moves next.
                if let preferred = choices.first(where: { $0.sessionKey == key }) { moveToBetterEndpoint(preferred) }
            } else if sessions.isEmpty && handoff.isEmpty {
                discovery.stop()
                watcher.stop()
                replyToTerminate()
            }
            return
        }
        guard let current = sessions[key], current.object === session else { return }
        sessions.removeValue(forKey: key)
        pendingHello.removeValue(forKey: key)
        // If the better endpoint failed before the receiver retired the old
        // slot, leave the old connection as primary. This opens nothing new.
        if !terminating, let parked = handoff.removeValue(forKey: key) {
            sessions[key] = parked
            SenderLog.info("Move to the \(current.choice.rank.label) ended for \(key): \(reason). Keeping the existing \(parked.choice.rank.label) connection until it closes.")
        }
        if terminating {
            cancelAllRetries()
            if sessions.isEmpty && handoff.isEmpty {
                discovery.stop()
                watcher.stop()
                replyToTerminate()
            }
            return
        }

        if let view = current.view {
            // Closing the picture is the switch, and the answer to a receiver in
            // send mode until it is opened again there. After any other end the
            // window waits for the next offer, or for the next try of this one,
            // unless nothing asks for it any more.
            endedViews[key] = view
            guard wantsView(key), !byPerson else {
                if byPerson { dialPolicy.passOver(key, offers: viewOffers + [current.choice]) }
                if byPerson, showsScreen(key), let peer = current.choice.credential.peer {
                    switchView(false, hostID: peer.hostID)
                } else {
                    closeView(key)
                }
                return
            }
            if !view.awaitsNext, !authFailed, reloadRedials[key] == nil { dialPolicy.passOver(key, offers: viewOffers) }
        }
        if expectedReload || reloadRedials[key]?.isFresh(current.publication) == false {
            // End of a retiring socket: no authentication latch, path penalty or failure banner.
            rematchAdvertisements()
            return
        }
        if updateRefusal?.passesOverOpening == true {
            let offers = advertisements.compactMap { $0.choice(matching: storedPeers, role: .update) }
            dialPolicy.passOver(key, offers: offers + [current.choice])
            sessionErrors[key] = reason
            resetRetry(for: key)
            rematchAdvertisements()
            return
        }
        if let redial {
            // The receiver, not a local disconnect latch, decides when this
            // sender is next shown. Keep the notice through the new dial.
            if choices.contains(where: { $0.sessionKey == key }) { lobbyRedials[key] = redial }
            sessionErrors.removeValue(forKey: key)
            cancelRetry(for: key)
            reconnectBackoff.reset(for: key)
            immediateRetryCause.removeValue(forKey: key)
            lastAutoTried.removeValue(forKey: key)
            rebuildRows()
            autoConnectEligible()
            return
        }
        reloadRedials.removeValue(forKey: key) // A failure of the *new* connection is not the old shutdown.
        lobbyRedials.removeValue(forKey: key)
        if current.update == nil && reason.contains("-3801") {
            resetStaleScreenCaptureTCC()
            _ = CGRequestScreenCaptureAccess()
            problem = "Allow Screen Recording for LOCachy Extended Display in System Settings → Privacy & Security."
            showSetupWindow()
        } else if authFailed {
            authFailedKeys.insert(key)
            sessionErrors[key] = reason
            if let code = current.choice.credential.code {
                if choices.contains(where: { $0.sessionKey == key && $0.credential.code == code }) {
                    authFailedCode[key] = code
                } else {
                    authFailedKeys.remove(key)
                }
            } else if current.update == nil {
                showSetupWindow()
            }
        } else if reason == "Closed on this Mac" {
            // What the view waited for has not changed.
        } else if reason != "Stopped by the Mac"
            && reason != "Receiver ended the session"
            && reason != "Thunderbolt link disconnected"
            && reason != "Receiver advertisement updated"
            && reason != "Pairing credential updated"
            && reason != "Pairing credential forgotten" {
            sessionErrors[key] = reason
        } else {
            sessionErrors.removeValue(forKey: key)
        }

        rebuildRows()
        if !authFailed {
            let immediateReason = reason == "Receiver advertisement updated"
                || reason == "Receiver panel changed; reconnect to resize"
                || reason == "Pairing credential updated"
            let stillPresent = choices.contains(where: { $0.sessionKey == key })
            if reason == "Thunderbolt link disconnected" && !stillPresent {
                cancelRetry(for: key)
                reconnectBackoff.reset(for: key)
                immediateRetryCause.removeValue(forKey: key)
                lastAutoTried.removeValue(forKey: key)
            } else if immediateReason || (reason == "Thunderbolt link disconnected" && stillPresent) {
                // Allow one fast retry per cause so a legitimate resize, re-pair
                // or endpoint switch reconnects right away, but a repeating cause
                // falls into normal exponential backoff instead of looping every 0.3s.
                if immediateRetryCause[key] != reason {
                    immediateRetryCause[key] = reason
                    reconnectBackoff.reset(for: key)
                    scheduleRetry(for: key, delay: 0.3)
                } else {
                    let delay = reconnectBackoff.recordFailure(for: key, now: ProcessInfo.processInfo.systemUptime)
                    scheduleRetry(for: key, delay: delay)
                }
            } else if !stillPresent {
                // Receiver already left discovery; clear latches and backoff so
                // replug reconnects immediately once it reappears.
                cancelRetry(for: key)
                reconnectBackoff.reset(for: key)
                immediateRetryCause.removeValue(forKey: key)
                lastAutoTried.removeValue(forKey: key)
            } else {
                immediateRetryCause.removeValue(forKey: key)
                let delay = reconnectBackoff.recordFailure(for: key, now: ProcessInfo.processInfo.systemUptime)
                scheduleRetry(for: key, delay: delay)
                let pathFailed = ReceiverRouting.isPathFailure(reason)
                // Re-inspect Thunderbolt carrier state after an unexpected disconnect
                // or connect failure in case a physical unplug missed AF_ROUTE.
                if !current.state.isActive || pathFailed {
                    watcher.refresh()
                }
                if pathFailed { fallBack(from: current.choice) }
            }
        }
        // An import or forget may have put this same advertisement in the
        // other key space. Connect under its new key only after teardown.
        autoConnectEligible()
    }

    // MARK: - Actions

    // A stale menu or button must never send to a newer connection.
    private func perform(_ action: ReceiverAction) {
        if let offer = action.offer {
            if pairingClient == nil, pairingOffers.contains(where: { $0.key == offer.key }) { showCodeSheet(offer) }
            return
        }
        guard let actionSender = action.sender else {
            if sessions[action.key] == nil { connectPeer(for: action.key) }
            return
        }
        guard let session = sessions[action.key], session.sender === actionSender,
              let command = action.command, session.action == command else { return }
        actionSender.sendLobby(command)
    }

    private func connectPeer(for key: String) {
        guard sessions[key] == nil,
              let choice = choices.first(where: { $0.sessionKey == key }) else { return }
        cancelRetry(for: key)
        reconnectBackoff.reset(for: key)
        immediateRetryCause.removeValue(forKey: key)
        authFailedKeys.remove(key)
        authFailedCode.removeValue(forKey: key)
        sessionErrors.removeValue(forKey: key)
        lastAutoTried.removeValue(forKey: key)
        startSession(for: choice, byPerson: true)
    }

    @objc private func menuDisconnectAllPressed() {
        for session in sessions.values where session.action == .release {
            session.sender?.sendLobby(.release)
        }
    }

    @objc private func menuRemoveDisplay(_ sender: NSMenuItem) {
        guard let display = sender.representedObject as? ReceiverDisplay else { return }
        Task { await ReceiverDisplays.shared.letGo(display) }
    }

    private var readyUpdates: [RowItem] { rows.filter { $0.updateAction == .update } }

    @objc private func updateAllPressed() {
        let ready = readyUpdates
        guard ready.count >= 2 else { return }
        showUpdateOutputs(ready)
        // Each connection has its own nonblocking transport queue.
        ready.forEach { $0.update?.update() }
    }

    @objc private func showOutputPressed() {
        if let row = rows.first(where: { $0.key == selectedKey }) { showUpdateOutputs([row]) }
    }

    @objc private func menuShowOutputPressed(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String,
              let row = rows.first(where: { $0.key == key }) else { return }
        showUpdateOutputs([row])
    }

    private func showUpdateOutputs(_ hosts: [RowItem]) {
        var first: UpdateOutputWindow?
        var anchor = updateOutputs.values.first
        for row in hosts where row.canShowOutput {
            let key = row.key
            let output: UpdateOutputWindow
            if let existing = updateOutputs[key] {
                output = existing
            } else {
                output = UpdateOutputWindow(name: displayName(for: row))
                output.subtitle = row.updateStatus
                output.onClosed = { [weak self] in
                    guard let self else { return }
                    self.updateOutputs.removeValue(forKey: key)
                    self.sessions[ReceiverChoice.updateKey(key)]?.update?.follow(false)
                    if !self.terminating { self.leaveDock() }
                }
                updateOutputs[key] = output
                if let anchor {
                    anchor.addTabbedWindow(output, ordered: .above)
                } else {
                    anchor = output
                }
            }
            row.update?.follow(true)
            if first == nil { first = output }
        }
        if let first {
            first.tabGroup?.selectedWindow = first
            showUserWindow(first)
        }
    }

    @objc private func updatePressed() {
        guard let row = rows.first(where: { $0.key == selectedKey }),
              let session = row.update, let action = row.updateAction else { return }
        performUpdate(UpdateTarget(key: row.key, session: session, action: action))
    }

    @objc private func menuUpdatePressed(_ item: NSMenuItem) {
        if let target = item.representedObject as? UpdateTarget { performUpdate(target) }
    }

    private func performUpdate(_ target: UpdateTarget) {
        guard let row = rows.first(where: { $0.key == target.key }), row.update === target.session,
              let state = target.session.readyState else { return }
        switch target.action {
        case .check:
            guard row.updateAction == .update else { return }
            target.session.check()
        case .update:
            guard row.updateAction == .update else { return }
            showUpdateOutputs([row])
            target.session.update()
        case .cancel:
            guard row.updateAction == .cancel else { return }
            target.session.cancel()
        case .reload:
            guard row.canRestartConnection else { return }
            target.session.reload()
        case .trust, .choices:
            guard row.updateAction == target.action else { return }
            showUpdateSheet(target, state: state, name: displayName(for: row))
        }
    }

    @objc private func copyUpdateCommand(_ button: NSButton) {
        guard let command = button.identifier?.rawValue else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    private func showUpdateSheet(_ target: UpdateTarget, state: UpdateHostState, name: String) {
        guard window.attachedSheet == nil else { return }
        showUserWindow()
        let alert = NSAlert()
        alert.messageText = "\(target.action == .trust ? "Trust details" : "Provider choices") — \(name)"
        alert.informativeText = target.action == .trust
            ? "Review the keys and run the command on \(name) if you decide to trust them. The Mac never imports keys for you."
            : "Choose a package from each list. Replace PACKAGE in the command before running it on \(name)."
        alert.addButton(withTitle: "Resume Update").keyEquivalent = ""
        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
        let text: String
        let command: String
        if target.action == .trust {
            command = state.trustCommand
            text = (state.trustKeys.map {
                "Package: \($0.package)\nFingerprint: \($0.fingerprint)\nOrigin: \($0.origin)\nOwner: \($0.owner)"
            } + [command]).joined(separator: "\n\n")
        } else {
            command = state.choices.map(\.command).filter { !$0.isEmpty }.joined(separator: "\n")
            text = state.choices.map {
                "Capability: \($0.capability)\nRequirement: \($0.spec)\nPackages: \($0.options.joined(separator: ", "))\n\($0.command)"
            }.joined(separator: "\n\n")
        }
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.isSelectable = true
            view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            view.textContainerInset = NSSize(width: 6, height: 6)
        }
        scroll.borderType = .bezelBorder
        let copy = NSButton(title: "Copy Command", target: self, action: #selector(copyUpdateCommand(_:)))
        copy.identifier = NSUserInterfaceItemIdentifier(command)
        copy.isEnabled = !command.isEmpty
        let accessory = NSStackView(views: [scroll, copy])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: 460),
            scroll.heightAnchor.constraint(equalToConstant: 175)
        ])
        accessory.setFrameSize(accessory.fittingSize)
        alert.accessoryView = accessory
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            guard let row = self.rows.first(where: { $0.key == target.key }), row.update === target.session,
                  row.updateChoice != nil, let latest = target.session.readyState else {
                self.showNotice("The update connection changed. Select \(name) and try again.", isError: false)
                self.render()
                return
            }
            if latest.phase == state.phase {
                self.showUpdateOutputs([row])
                target.session.update()
            } else {
                self.showNotice("The update state changed. Review it before continuing.", isError: false)
                self.render()
            }
        }
    }

    private var viewOffers: [ReceiverChoice] {
        advertisements.compactMap { $0.choice(matching: storedPeers, role: .view, remembered: rememberedOverCable) }
    }

    private func showsScreen(_ key: String) -> Bool {
        storedPeers.contains { $0.showsScreen == true && ReceiverChoice.viewKey(ReceiverChoice.pairedKey($0.hostID)) == key }
    }

    // Its switch is on, or the person asked for it in send mode. An open view
    // also waits while a link is away with its offer, and for a reload.
    private func wantsView(_ key: String) -> Bool {
        if reloadRedials[key] != nil { return true }
        guard sendModes.asks(key) else { return showsScreen(key) }
        let offers = viewOffers.filter { $0.sessionKey == key }
        return offers.isEmpty || offers.contains(where: dialPolicy.asks)
    }

    private func closeUnwantedViews() {
        for key in Array(endedViews.keys) where !wantsView(key) { closeView(key) }
    }

    // A switch of a receiver's screen, remembered with the pairing.
    private func remember(_ choice: WritableKeyPath<StoredPeer, Bool?>, _ on: Bool, hostID: String) -> Bool {
        guard let index = storedPeers.firstIndex(where: { $0.hostID == hostID }) else { return false }
        storedPeers[index][keyPath: choice] = on
        do {
            try peerStore.set(choice, on, hostID: hostID)
        } catch {
            showNotice("The switch works now, but could not be remembered: \(error)", isError: true)
        }
        return true
    }

    // "Sound", of the view that is open and of the next ones.
    private func switchSound(_ on: Bool, hostID: String) {
        guard remember(\.playsSound, on, hostID: hostID) else { return }
        sessions[ReceiverChoice.viewKey(ReceiverChoice.pairedKey(hostID))]?.view?.playsSound = on
        rebuildRows()
    }

    // "Show NAME's screen".
    private func switchView(_ on: Bool, hostID: String) {
        let key = ReceiverChoice.viewKey(ReceiverChoice.pairedKey(hostID))
        guard sendModes.asks(key) || remember(\.showsScreen, on, hostID: hostID) else { return }
        if on {
            openView(key)
        } else {
            dialPolicy.passOver(key, offers: viewOffers)
            closeView(key)
        }
        rebuildRows()
    }

    // For a click: at once when the receiver offers its screen.
    private func openView(_ key: String) {
        dialPolicy.ask(key, offers: viewOffers)
        connectPeer(for: key)
        if !choices.contains(where: { $0.sessionKey == key }) {
            showNotice("The screen opens as soon as the receiver offers it.", isError: false)
            render()
        }
    }

    private func closeView(_ key: String) {
        endedViews.removeValue(forKey: key)?.close()
        reloadRedials.removeValue(forKey: key)
        sessionErrors.removeValue(forKey: key)
        resetRetry(for: key)
        sessions[key]?.view?.close()
        leaveDock()
        rebuildRows()
    }

    @objc private func menuViewPressed(_ sender: NSMenuItem) {
        if let hostID = sender.representedObject as? String { switchView(sender.state != .on, hostID: hostID) }
    }

    @objc private func menuSoundPressed(_ sender: NSMenuItem) {
        if let hostID = sender.representedObject as? String { switchSound(sender.state != .on, hostID: hostID) }
    }

    @objc private func soundSwitchPressed() {
        guard let peer = rows.first(where: { $0.key == selectedKey })?.storedPeer else { return }
        switchSound(soundSwitch.state == .on, hostID: peer.hostID)
    }

    @objc private func viewSwitchPressed() {
        guard let peer = rows.first(where: { $0.key == selectedKey })?.storedPeer else { return }
        switchView(viewSwitch.state == .on, hostID: peer.hostID)
    }

    @objc private func menuReceiverAction(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? ReceiverAction { perform(action) }
    }

    @objc private func menuShowWindowPressed() {
        showUserWindow()
    }

    @objc private func connectPressed() {
        if let key = selectedKey, let row = rows.first(where: { $0.key == key }), row.canAct { perform(row.menuAction) }
    }

    @objc private func pairPressed() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Pair LOCachy Receiver"
        alert.informativeText = "Paste the pairing token or URI shown by LOCachy (locachy-pair://v1?… or locachy-pair-v1:…)."
        alert.addButton(withTitle: "Save Token")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "locachy-pair://v1?host=…&id=…&code=…"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        let rawToken = field.stringValue
        do {
            let peer = try PeerStore.parsePairingToken(rawToken)
            try peerStore.save(peer)
            problem = nil
            selectedKey = ReceiverChoice.pairedKey(peer.hostID)
            reloadStoredPeers(resetHostID: peer.hostID)
        } catch {
            problem = String(describing: error)
            render()
        }
    }

    private func showCodeSheet(_ offer: PairingOffer) {
        do {
            try Spake2PlusProver.requireLibrary()
        } catch {
            pairingErrors[offer.key] = String(describing: error)
            showNotice(String(describing: error), isError: true)
            rebuildRows()
            return
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Pair with \(offer.receiverName)"
        alert.informativeText = "Type the 8-digit code shown on the receiver. The name \(offer.receiverName) is not verified until pairing succeeds; the receiver then asks to confirm this Mac's name."
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        field.placeholderString = "1234 5678"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        let text = field.stringValue
        field.stringValue = ""
        guard response == .alertFirstButtonReturn, pairingClient == nil else { return }
        var code: [UInt8]
        do {
            code = try PairingCode.pairingDigits(text)
        } catch {
            pairingErrors[offer.key] = String(describing: error)
            rebuildRows()
            return
        }
        defer { PairingCode.zero(&code) }
        // The window may have closed, or been re-advertised, while the sheet was open.
        guard let offer = pairingOffers.first(where: { $0.key == offer.key }) else {
            showNotice(PairingFailure.windowClosed.description, isError: true)
            render()
            return
        }
        let client = CodePairingClient(offer: offer, code: code, name: PeerStore.localName)
        pairingClient = (offer.key, client)
        pairingErrors.removeValue(forKey: offer.key)
        rebuildRows()
        client.start { [weak self] result in
            guard let self, self.pairingClient?.client === client else { return }
            self.pairingClient = nil
            switch result {
            case .success(let granted):
                self.pairedOffers.insert(offer.key)
                self.selectedKey = ReceiverChoice.pairedKey(granted.hostID)
                self.store(granted, notice: "Paired with \(granted.name)")
            case .failure(let failure):
                // The receiver counts attempts and shows its limit; a closed window answers the next try.
                self.pairingErrors[offer.key] = failure.description
                self.showNotice(failure.description, isError: true)
                self.rebuildRows()
            }
        }
    }

    // Code pairing and cable remember store a credential the way a token import does.
    private func store(_ result: PairingResult, notice text: String) {
        do {
            let peer = try peerStore.save(result)
            SenderLog.info("\(text) (host=\(peer.hostID))")
            showNotice(text, isError: false)
            reloadStoredPeers(resetHostID: peer.hostID)
        } catch {
            showNotice("\(result.name) granted this Mac a credential, but it could not be stored: \(error)", isError: true)
            rebuildRows()
        }
    }

    private func showNotice(_ text: String, isError: Bool) {
        notice = (text, isError)
        noticeClear?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.notice = nil
            self?.render()
        }
        noticeClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    @objc private func forgetPressed() {
        guard let key = selectedKey,
              let row = rows.first(where: { $0.key == key }),
              let stored = row.storedPeer else { return }
        do {
            _ = try peerStore.remove(hostID: stored.hostID)
            problem = nil
            reloadStoredPeers(resetHostID: stored.hostID)
        } catch {
            problem = "Could not forget \(stored.displayName): \(error)"
            render()
        }
    }

    private func reloadStoredPeers(resetHostID: String? = nil) {
        let previous = Dictionary(uniqueKeysWithValues: storedPeers.map { ($0.hostID, $0.pskBase32) })
        storedPeers = peerStore.all()
        let current = Dictionary(uniqueKeysWithValues: storedPeers.map { ($0.hostID, $0.pskBase32) })
        var changed = Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] }
        if let resetHostID { changed.insert(resetHostID) }
        for hostID in changed {
            let peerKey = ReceiverChoice.pairedKey(hostID), viewKey = ReceiverChoice.viewKey(peerKey)
            let updateKey = ReceiverChoice.updateKey(peerKey)
            if current[hostID] == nil {
                closeView(viewKey)
                updateOutputs[peerKey]?.close()
            }
            dialPolicy.allow(updateKey)
            for key in [peerKey, viewKey, updateKey] {
                reloadRedials.removeValue(forKey: key)
                resetRetry(for: key)
                authFailedKeys.remove(key)
                authFailedCode.removeValue(forKey: key)
                lobbyRedials.removeValue(forKey: key)
                sessionErrors.removeValue(forKey: key)
                // Importing a new key replaces a live paired connection; forgetting
                // a key closes every live connection made with it, on any link.
                if previous[hostID] != current[hostID] {
                    let reason = current[hostID] == nil ? "Pairing credential forgotten" : "Pairing credential updated"
                    stopSession(key, reason: reason, returns: current[hostID] != nil)
                    handoff[key]?.sender?.stop(reason, returns: current[hostID] != nil)
                }
            }
        }
        rematchAdvertisements()
    }

    @objc private func retryPressed() {
        problem = nil
        discoveryErrorIsPolicy = false
        authFailedKeys.removeAll()
        authFailedCode.removeAll()
        lobbyRedials.removeAll()
        sessionErrors.removeAll()
        lastAutoTried.removeAll()
        cancelAllRetries()
        reconnectBackoff.resetAll()
        immediateRetryCause.removeAll()
        refreshPermissions()
        discovery.restart()
        reloadStoredPeers()
        watcher.refresh()
    }

    @objc private func recordingPressed() {
        _ = CGRequestScreenCaptureAccess()
        openSettings("Privacy_ScreenCapture")
        refreshPermissions()
    }

    @objc private func accessibilityPressed() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openSettings("Privacy_Accessibility")
        refreshPermissions()
    }

    @objc private func networkPressed() { openSettings("Privacy_LocalNetwork") }

    private func openSettings(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + anchor) else { return }
        NSWorkspace.shared.open(url)
    }
}
