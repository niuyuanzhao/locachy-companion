// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import dnssd
import Foundation

// For one receiver: the cable, then a wired LAN endpoint, then a wireless LAN
// endpoint (TXT `w=1`). A lower rank is dialed first.
enum EndpointRank: Int, Comparable {
    case cable, wiredLAN, wirelessLAN

    init(_ link: LinkKind, wireless: Bool) {
        self = link == .cable ? .cable : wireless ? .wirelessLAN : .wiredLAN
    }

    var label: String {
        switch self {
        case .cable: return "cable"
        case .wiredLAN: return "wired network"
        case .wirelessLAN: return "wireless network"
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

// One endpoint of a receiver: `receiverKey` names the receiver across its endpoints.
protocol RankedEndpoint {
    var receiverKey: String { get }
    var rank: EndpointRank { get }
}

struct ReceiverChoice: Equatable, RankedEndpoint {
    enum Credential: Equatable {
        case paired(StoredPeer)
        case session(String)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.paired(let lhs), .paired(let rhs)):
                return lhs.hostID == rhs.hostID && lhs.pskBase32 == rhs.pskBase32
            case (.session(let lhs), .session(let rhs)):
                return lhs == rhs
            default:
                return false
            }
        }

        var peer: StoredPeer? {
            if case .paired(let peer) = self { return peer }
            return nil
        }

        var code: String? {
            if case .session(let code) = self { return code }
            return nil
        }
    }

    let name: String
    let link: ReceiverLink
    let address: String
    let port: UInt16
    let credential: Credential
    let rank: EndpointRank

    var id: String { "\(link.index)/\(name)" }
    var peerKey: String { credential.peer.map { Self.pairedKey($0.hostID) } ?? "instance:\(name)" }
    var receiverKey: String { peerKey }
    static func pairedKey(_ hostID: String) -> String { "paired:\(hostID)" }
}

// One endpoint per receiver, the best-ranked one; stable discovery order breaks
// ties and orders receivers within a rank. A worse-ranked offer never hides a
// better one for the same receiver or displaces one within the dial cap.
enum ReceiverRouting {
    static func preferred<Endpoint: RankedEndpoint>(_ offers: [Endpoint]) -> [Endpoint] {
        var best: [String: Endpoint] = [:]
        var order: [String] = []
        for offer in offers {
            let key = offer.receiverKey
            if let previous = best[key] {
                guard offer.rank < previous.rank else { continue }
            } else {
                order.append(key)
            }
            best[key] = offer
        }
        return order.enumerated().compactMap { index, key in best[key].map { (index, $0) } }
            .sorted { ($0.1.rank, $0.0) < ($1.1.rank, $1.0) }
            .map(\.1)
    }

    // Only a move to a better-ranked endpoint of the same paired receiver may
    // overlap a connection. The receiver retires the old slot once the new
    // one authenticates.
    static func canDial(_ offer: ReceiverChoice, beside current: ReceiverChoice?) -> Bool {
        guard let current else { return true }
        return current.peerKey == offer.peerKey && offer.rank < current.rank
            && current.credential == offer.credential && offer.credential.peer != nil
    }
}

struct DiscoveryAdvertisement: Equatable {
    let nonce: Data
    let tags: Set<Data>
    let code: String?
    // The receiver name of an open pairing window (LAN `pair=1`); unverified.
    var pairName: String? = nil
    // A LAN publication on the receiver's wireless interface (`w=1`).
    var wireless = false
}

// An open pairing window on a LAN receiver that holds no credential of ours.
// The name comes from unauthenticated TXT data until the pairing succeeds.
struct PairingOffer: Equatable, RankedEndpoint {
    let instance: String
    let link: ReceiverLink
    let address: String
    let nonce: Data
    let receiverName: String
    let rank: EndpointRank

    // One receiver's publications (wired and wireless under different instance
    // names, on any link) share the offer's nonce; never derived from a stored
    // peer or from an instance name.
    var key: String { "pair:\(Wire.hex(nonce))" }
    var receiverKey: String { key }
}

// Keep even currently unmatched advertisements so changing the credential
// store can make them eligible without restarting the browser.
struct ResolvedReceiver {
    let name: String
    let link: ReceiverLink
    let address: String
    let advertisement: DiscoveryAdvertisement

    var rank: EndpointRank { EndpointRank(link.kind, wireless: advertisement.wireless) }

    func pairingOffer(matching peers: [StoredPeer]) -> PairingOffer? {
        guard link.kind == .lan, let receiverName = advertisement.pairName,
              !peers.contains(where: { $0.matches(advertisement) }) else { return nil }
        return PairingOffer(instance: name, link: link, address: address, nonce: advertisement.nonce,
                            receiverName: receiverName, rank: rank)
    }

    func choice(matching peers: [StoredPeer]) -> ReceiverChoice? {
        let credential: ReceiverChoice.Credential
        if let peer = peers.first(where: { $0.matches(advertisement) }) {
            credential = .paired(peer)
        } else if link.kind == .cable, let code = advertisement.code {
            credential = .session(code)
        } else {
            return nil
        }
        return ReceiverChoice(name: name, link: link, address: address, port: DiscoveryProfile.port,
                              credential: credential, rank: rank)
    }
}

enum DiscoveryProfile {
    static let type = "_locachy-ext._tcp"
    static let domain = "local."
    static let port: UInt16 = 27183
    private static let tagKeys = ["t0", "t1", "t2"]
    // `w=1` marks a LAN publication on the receiver's wireless interface, made
    // under its own instance and host name; absent means wired, and the cable
    // never carries it (extdisplay-broker-protocol.h).
    static let wirelessKey = "w"
    private static let allowedTXTKeys = Set(["pv", "n", "code", "pair", "name", wirelessKey] + tagKeys)
    private static let tagsPerField = 15
    private static let maxTags = 32
    // Three 240-character tag fields plus pv, nonce, code, pair, name, w and DNS-SD length bytes.
    static let maxTXTBytes = 1024

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 63
            && name.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
    }

    static func parseTXT(_ data: Data, link: LinkKind = .cable) -> DiscoveryAdvertisement? {
        guard !data.isEmpty, data.count <= maxTXTBytes else { return nil }
        let bytes = Array(data)
        var offset = 0, fields: [String: String] = [:]
        while offset < bytes.count {
            let count = Int(bytes[offset]); offset += 1
            guard count > 0, count <= bytes.count - offset,
                  let field = String(bytes: bytes[offset..<offset + count], encoding: .ascii),
                  field.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return nil }
            offset += count
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            let key = pair[0].lowercased() // DNS-SD TXT keys are case-insensitive.
            guard allowedTXTKeys.contains(key), fields[key] == nil else { return nil }
            if key == wirelessKey, link != .lan || pair[1] != "1" { return nil }
            // Retain the key for duplicate detection, but never parse or save a
            // LAN code, and never offer pairing over the cable.
            let ignored = link == .lan ? key == "code" : key == "pair" || key == "name"
            fields[key] = ignored ? "" : String(pair[1])
        }
        var pairName: String?
        if link == .lan, fields["pair"] != nil || fields["name"] != nil {
            // An open pairing window advertises both keys, or neither.
            guard fields["pair"] == "1", let name = Wire.wireName(fields["name"], allowEmpty: false) else { return nil }
            pairName = name
        }
        guard fields["pv"] == "4", let nonceHex = fields["n"],
              nonceHex.utf8.count == PSKDerivation.nonceBytes * 2,
              let nonce = Wire.decodeHex(nonceHex) else { return nil }

        let tagBytes = PSKDerivation.tagBytes
        var tags = Set<Data>()
        var tagCount = 0
        for (index, field) in tagKeys.enumerated() {
            guard let hex = fields[field] else { continue }
            let length = hex.utf8.count
            guard tagCount == index * tagsPerField, length > 0,
                  length <= tagsPerField * tagBytes * 2, length.isMultiple(of: tagBytes * 2),
                  let decoded = Wire.decodeHex(hex) else { return nil }
            tagCount += decoded.count / tagBytes
            guard tagCount <= maxTags else { return nil }
            for offset in stride(from: 0, to: decoded.count, by: tagBytes) {
                tags.insert(Data(decoded[offset..<offset + tagBytes]))
            }
        }

        let code = link == .cable ? fields["code"] : nil
        if let code {
            guard var decoded = try? PeerStore.decodePSK(code) else { return nil }
            decoded.resetBytes(in: 0..<decoded.count)
        }
        return DiscoveryAdvertisement(nonce: nonce, tags: tags, code: code, pairName: pairName,
                                      wireless: fields[wirelessKey] != nil)
    }

    static func address(_ source: sockaddr_in6, on index: UInt32) -> String? {
        guard source.sin6_family == sa_family_t(AF_INET6), index != 0,
              source.sin6_scope_id == 0 || source.sin6_scope_id == index else { return nil }
        var address = source.sin6_addr
        guard withUnsafeBytes(of: address, { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 }) else { return nil }
        // BSD may embed the scope in bytes 2/3 of a link-local sockaddr.
        let embedded = withUnsafeBytes(of: address) { UInt32($0[2]) << 8 | UInt32($0[3]) }
        guard embedded == 0 || embedded == index else { return nil }
        withUnsafeMutableBytes(of: &address) { $0[2] = 0; $0[3] = 0 }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { return nil }
        return String(cString: text)
    }
}

// Per-peer exponential backoff for automatic reconnection so transient
// Thunderbolt or WindowServer failures retry promptly at first without
// spinning in a tight loop, and reset immediately on physical replug or success.
struct ReconnectBackoff {
    static let baseDelay: TimeInterval = 1.5
    static let maxDelay: TimeInterval = 30.0

    private var failures: [String: Int] = [:]
    private var earliestAttempt: [String: TimeInterval] = [:]

    mutating func recordFailure(for key: String, now: TimeInterval) -> TimeInterval {
        let count = (failures[key] ?? 0) + 1
        failures[key] = count
        let shift = min(count - 1, 5)
        let delay = min(Self.maxDelay, Self.baseDelay * Double(1 << shift))
        earliestAttempt[key] = now + delay
        return delay
    }

    func canAttempt(_ key: String, now: TimeInterval) -> Bool {
        guard let readyAt = earliestAttempt[key] else { return true }
        return now >= readyAt
    }

    func remainingDelay(for key: String, now: TimeInterval) -> TimeInterval {
        guard let readyAt = earliestAttempt[key] else { return 0 }
        return max(0, readyAt - now)
    }

    func failureCount(for key: String) -> Int {
        failures[key] ?? 0
    }

    mutating func reset(for key: String) {
        failures.removeValue(forKey: key)
        earliestAttempt.removeValue(forKey: key)
    }

    mutating func resetAll() {
        failures.removeAll()
        earliestAttempt.removeAll()
    }
}

// DNS-SD callbacks, references and their contexts all live on the main queue.
// A browse is always scoped to one validated interface; no Any-interface browse,
// unicast DNS resolver, multicast reflection or discovery fallback exists.
final class ReceiverDiscovery {
    private var browsers: [UInt32: LinkBrowser] = [:]
    private var lastLinks: [ReceiverLink] = []
    var onChange: (([ResolvedReceiver]) -> Void)?
    var onError: ((String, Bool) -> Void)?

    // Refresh existing browsers without dropping their resolved offers. This
    // also finds new dock peers on an already active cable bridge.
    func update(_ links: [ReceiverLink], refresh: Bool = false) {
        lastLinks = links
        let wanted = Dictionary(links.prefix(16).map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, browser) in Array(browsers) where wanted[index] != browser.link {
            browser.stop(); browsers.removeValue(forKey: index)
        }
        for link in wanted.values {
            if let browser = browsers[link.index] {
                if refresh { browser.refreshBrowse() }
            } else {
                let browser = LinkBrowser(link: link)
                browser.onChange = { [weak self] in self?.changed() }
                browser.onError = { [weak self] message, isPolicy in self?.onError?(message, isPolicy) }
                browsers[link.index] = browser
                browser.start()
            }
        }
        changed()
    }

    func restart() {
        for browser in browsers.values { browser.stop() }
        browsers.removeAll()
        update(lastLinks)
    }

    private func changed() {
        let receivers = browsers.values.flatMap { $0.receivers }
            .sorted { ($0.link.index, $0.name) < ($1.link.index, $1.name) }
        onChange?(receivers)
    }

    func stop() {
        lastLinks = []
        for browser in browsers.values { browser.stop() }
        browsers.removeAll()
        onChange?([])
    }
    deinit { for browser in browsers.values { browser.stop() } }
}

enum DiscoveryErrorClassifier {
    static func isPolicyDenied(_ code: DNSServiceErrorType) -> Bool {
        code == kDNSServiceErr_PolicyDenied || code == kDNSServiceErr_NotPermitted
    }

    static func message(for code: DNSServiceErrorType) -> String {
        if isPolicyDenied(code) {
            return "Local Network access was denied. Enable it for this app in System Settings → Privacy & Security → Local Network."
        }
        return "Receiver discovery failed (DNS-SD error \(code)). Retry when the link is ready."
    }
}

private final class LinkBrowser {
    let link: ReceiverLink
    private var ref: DNSServiceRef?
    private var services: [String: DiscoveredService] = [:]
    private var retryWork: DispatchWorkItem?
    private var restartDelay: TimeInterval = 1.5
    private var stopped = false
    var onChange: (() -> Void)?
    var onError: ((String, Bool) -> Void)?
    var receivers: [ResolvedReceiver] { services.values.compactMap { $0.receiver } }

    init(link: ReceiverLink) { self.link = link }

    func start() {
        guard !stopped else { return }
        retryWork?.cancel(); retryWork = nil
        if let ref = ref { DNSServiceRefDeallocate(ref); self.ref = nil }
        let status = DNSServiceBrowse(&ref, 0, link.index, DiscoveryProfile.type, DiscoveryProfile.domain,
            { _, flags, index, error, name, type, domain, context in
                guard let context else { return }
                let owner = Unmanaged<LinkBrowser>.fromOpaque(context).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError else { owner.handleBrowseError(error); return }
                guard index == owner.link.index, let name, let type, let domain else { return }
                owner.browse(flags: flags, name: String(cString: name), type: String(cString: type), domain: String(cString: domain))
            }, Unmanaged.passUnretained(self).toOpaque())
        guard status == kDNSServiceErr_NoError, let ref else { handleBrowseError(status); return }
        let scheduled = DNSServiceSetDispatchQueue(ref, .main)
        if scheduled != kDNSServiceErr_NoError {
            DNSServiceRefDeallocate(ref)
            self.ref = nil
            handleBrowseError(scheduled)
        }
    }

    private func handleBrowseError(_ code: DNSServiceErrorType) {
        guard !stopped else { return }
        if let ref = ref { DNSServiceRefDeallocate(ref); self.ref = nil }
        for service in services.values { service.stop() }
        services.removeAll()
        onChange?()
        let policy = DiscoveryErrorClassifier.isPolicyDenied(code)
        onError?(DiscoveryErrorClassifier.message(for: code), policy)
        // Policy denial also retries on a slower cadence: there is no Local
        // Network permission change callback (TN3179), and DNSServiceBrowse
        // does not recover automatically once its ref is deallocated.
        scheduleRestart(delay: policy ? 5.0 : nil)
    }

    private func scheduleRestart(delay fixedDelay: TimeInterval? = nil) {
        retryWork?.cancel()
        let delay: TimeInterval
        if let fixedDelay {
            delay = fixedDelay
        } else {
            delay = restartDelay
            restartDelay = min(15.0, restartDelay * 2.0)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.start()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // Backoff restarts only after a receiver actually resolves, so a receiver that
    // is listed but never resolvable cannot cause a tight restart loop.
    private func serviceChanged() {
        if services.values.contains(where: { $0.receiver != nil }) { restartDelay = 1.5 }
        onChange?()
    }

    private func browse(flags: DNSServiceFlags, name: String, type: String, domain: String) {
        guard !stopped, DiscoveryProfile.validName(name), type == DiscoveryProfile.type + ".", domain == DiscoveryProfile.domain else { return }
        if flags & DNSServiceFlags(kDNSServiceFlagsAdd) == 0 {
            services.removeValue(forKey: name)?.stop(); onChange?(); return
        }
        if let existing = services[name] {
            if existing.isActive { return }
            existing.stop()
            services.removeValue(forKey: name)
        }
        guard services.count < 16 else { return }
        let service = DiscoveredService(link: link, name: name)
        service.onChange = { [weak self] in self?.serviceChanged() }
        service.onError = { [weak self] msg, policy in self?.onError?(msg, policy) }
        service.onInvalidated = { [weak self, weak service] policyDenied in
            guard let self, let service, self.services[name] === service else { return }
            // A single unresolvable receiver must not wedge discovery: drop only this
            // entry and re-browse after backoff so a still-present service is found again.
            self.services.removeValue(forKey: name)
            self.onChange?()
            if !self.stopped { self.scheduleRestart(delay: policyDenied ? 5.0 : nil) }
        }
        services[name] = service
        service.start()
    }

    func refreshBrowse() {
        guard !stopped else { return }
        for (name, service) in Array(services) where service.receiver == nil || !service.isActive {
            service.stop()
            services.removeValue(forKey: name)
        }
        start()
    }

    func stop() {
        stopped = true
        retryWork?.cancel(); retryWork = nil
        if let ref = ref { DNSServiceRefDeallocate(ref) }; ref = nil
        for service in services.values { service.stop() }
        services.removeAll()
    }
    deinit { stop() }
}

private final class DiscoveredService {
    let link: ReceiverLink
    let name: String
    var receiver: ResolvedReceiver? {
        guard let advertisement, let address = knownAddresses.first else { return nil }
        return ResolvedReceiver(name: name, link: link, address: address, advertisement: advertisement)
    }
    var onChange: (() -> Void)?
    var onError: ((String, Bool) -> Void)?
    var onInvalidated: ((Bool) -> Void)?
    private var resolve: DNSServiceRef?
    private var addresses: DNSServiceRef?
    private var timeout: DispatchWorkItem?
    private var host = ""
    private var advertisement: DiscoveryAdvertisement?
    private var knownAddresses: [String] = []
    private var stopped = false
    var isActive: Bool { !stopped && resolve != nil }

    init(link: ReceiverLink, name: String) { self.link = link; self.name = name }
    func start() {
        guard !stopped else { return }
        let status = DNSServiceResolve(&resolve, DNSServiceFlags(kDNSServiceFlagsForceMulticast), link.index,
            name, DiscoveryProfile.type, DiscoveryProfile.domain,
            { _, _, index, error, _, target, port, length, txt, context in
                guard let context else { return }
                let owner = Unmanaged<DiscoveredService>.fromOpaque(context).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError else { owner.handleServiceError(error); return }
                guard index == owner.link.index, let target, let txt else { return }
                owner.resolved(target: String(cString: target), port: UInt16(bigEndian: port), txt: Data(bytes: txt, count: Int(length)))
            }, Unmanaged.passUnretained(self).toOpaque())
        guard status == kDNSServiceErr_NoError, let resolve else { handleServiceError(status); return }
        let scheduled = DNSServiceSetDispatchQueue(resolve, .main)
        guard scheduled == kDNSServiceErr_NoError else { handleServiceError(scheduled); return }
        let work = DispatchWorkItem { [weak self] in self?.expirePending() }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func handleServiceError(_ code: DNSServiceErrorType) {
        guard !stopped else { return }
        let policy = DiscoveryErrorClassifier.isPolicyDenied(code)
        // Transient per-service errors (e.g. NoSuchRecord, Timeout, BadInterfaceIndex
        // during hot-unplug) invalidate this service entry cleanly without blocking
        // future re-discovery or raising a sticky UI error banner.
        if policy {
            onError?(DiscoveryErrorClassifier.message(for: code), true)
        }
        stop()
        onInvalidated?(policy)
    }

    private func resolved(target: String, port: UInt16, txt: Data) {
        guard !stopped else { return }
        guard port == DiscoveryProfile.port, let adv = DiscoveryProfile.parseTXT(txt, link: link.kind), target.utf8.count <= 253,
              target.lowercased().hasSuffix(".local."), !target.contains("%"),
              target.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7f }) else {
            if let addresses = addresses { DNSServiceRefDeallocate(addresses) }; addresses = nil
            host = ""; advertisement = nil; knownAddresses.removeAll(); onChange?()
            return
        }
        let changed = advertisement != adv
        advertisement = adv
        if host == target, addresses != nil {
            if changed && receiver != nil { onChange?() }
            return
        }
        if let addresses = addresses { DNSServiceRefDeallocate(addresses) }; addresses = nil
        knownAddresses.removeAll()
        onChange?()
        host = target
        let status = DNSServiceGetAddrInfo(&addresses, DNSServiceFlags(kDNSServiceFlagsForceMulticast), link.index,
            DNSServiceProtocol(kDNSServiceProtocol_IPv6), target,
            { _, flags, index, error, _, address, ttl, context in
                guard let context else { return }
                let owner = Unmanaged<DiscoveredService>.fromOpaque(context).takeUnretainedValue()
                guard error == kDNSServiceErr_NoError else { owner.handleServiceError(error); return }
                guard index == owner.link.index, let address, address.pointee.sa_family == sa_family_t(AF_INET6) else { return }
                let v6 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee
                guard let text = DiscoveryProfile.address(v6, on: index) else { return }
                owner.address(text, add: flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, ttl: ttl)
            }, Unmanaged.passUnretained(self).toOpaque())
        guard status == kDNSServiceErr_NoError, let addresses else { handleServiceError(status); return }
        let scheduled = DNSServiceSetDispatchQueue(addresses, .main)
        if scheduled != kDNSServiceErr_NoError {
            DNSServiceRefDeallocate(addresses)
            self.addresses = nil
            handleServiceError(scheduled)
        }
    }

    private func address(_ text: String, add: Bool, ttl: UInt32) {
        guard !stopped else { return }
        if !add || ttl == 0 {
            let selected = knownAddresses.first == text
            knownAddresses.removeAll { $0 == text }
            if selected { onChange?() }
            return
        }
        guard advertisement != nil else { return }
        timeout?.cancel(); timeout = nil
        guard !knownAddresses.contains(text) else { return }
        // Prefer a newly announced link-local IPv6 address so a receiver that
        // changes address after replug/reboot moves before the old TTL expires.
        knownAddresses.insert(text, at: 0)
        if knownAddresses.count > 8 { knownAddresses.removeLast(knownAddresses.count - 8) }
        // No local TTL timer: the long-lived GetAddrInfo query reports expiry as a
        // removal, while cache refreshes never repeat the Add event, so a local timer
        // would drop a live receiver. Cable loss is handled by LinkWatcher, which
        // stops this interface's browser when no Thunderbolt carrier remains.
        onChange?()
    }

    private func expirePending() {
        guard !stopped else { return }
        stop()
        onInvalidated?(false)
    }

    func stop() {
        stopped = true
        timeout?.cancel(); timeout = nil
        if let resolve = resolve { DNSServiceRefDeallocate(resolve) }; resolve = nil
        if let addresses = addresses { DNSServiceRefDeallocate(addresses) }; addresses = nil
        knownAddresses.removeAll()
        advertisement = nil
    }
    deinit { stop() }
}

// Selects the most human-readable label for a receiver across the menu bar and
// window table: prefer the authenticated HELLO hostname/displayLabel (active or
// remembered from the last session on this link) and stored paired displayName
// over the random per-session mDNS service name (e.g. LOCachy-<16 hex>).
enum ReceiverDisplayName {
    static func preferred(
        activeLabel: String?,
        rememberedLabel: String?,
        storedName: String?,
        advertisedName: String?,
        fallbackKey: String
    ) -> String {
        for candidate in [activeLabel, rememberedLabel, storedName, advertisedName] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return fallbackKey
    }
}
