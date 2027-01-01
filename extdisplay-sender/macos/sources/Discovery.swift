// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import dnssd
import Foundation

// For one receiver: the cable, then the LAN path with fewer wireless ends. Both
// computers have one: this Mac's by its interface type, the receiver's by TXT
// `w=1`. A lower rank is dialed first.
enum EndpointRank: Int, Comparable {
    case cable, wiredLAN, halfWirelessLAN, wirelessLAN

    init(_ link: ReceiverLink, wireless: Bool) {
        self = link.kind == .cable ? .cable
            : link.wireless && wireless ? .wirelessLAN
            : link.wireless || wireless ? .halfWirelessLAN : .wiredLAN
    }

    var label: String {
        switch self {
        case .cable: return "cable"
        case .wiredLAN: return "wired network"
        case .halfWirelessLAN, .wirelessLAN: return "wireless network"
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

// One endpoint of a receiver: `receiverKey` names the receiver across its
// endpoints, `wireless` is the receiver's own interface.
protocol RankedEndpoint {
    var receiverKey: String { get }
    var link: ReceiverLink { get }
    var wireless: Bool { get }
}

extension RankedEndpoint {
    var rank: EndpointRank { EndpointRank(link, wireless: wireless) }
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
    var wireless = false
    var role = SessionRole.display
    // A receiver in send mode: its screen is all it offers.
    var asksNow = false

    // The receiver's instance name stands for one opening of its program: it
    // stays when the offer goes out again with a new nonce (a pairing window, a
    // new pairing). On a wireless interface its token is complemented.
    var opening: String {
        guard wireless, let token = Wire.decodeHex(String(name.suffix(16))) else { return name }
        return name.dropLast(16) + Wire.hex(Data(token.map(~)))
    }

    // One dial target. The two directions of one receiver are two of them.
    var id: String { "\(role)/\(link.index)/\(name)" }
    // One path to the receiver: the link and the address on it.
    var endpointKey: String { "\(link.index)/\(address)" }
    var peerKey: String { credential.peer.map { Self.pairedKey($0.hostID) } ?? Self.instanceKey(name) }
    // Routing, backoff and errors are kept per role and receiver.
    var sessionKey: String {
        switch role {
        case .view: return Self.viewKey(peerKey)
        case .update: return Self.updateKey(peerKey)
        case .display, .pairing: return peerKey
        }
    }
    var receiverKey: String { sessionKey }
    static func pairedKey(_ hostID: String) -> String { "paired:\(hostID)" }
    static func instanceKey(_ name: String) -> String { "instance:\(name)" }
    static func viewKey(_ peerKey: String) -> String { "view:\(peerKey)" }
    static func updateKey(_ peerKey: String) -> String { "update:\(peerKey)" }
}

// One endpoint per receiver, the best-ranked one; stable discovery order breaks
// ties and orders receivers within a rank. A worse-ranked offer never hides a
// better one for the same receiver or displaces one within the dial cap. A
// skipped (unreachable) endpoint yields to any other endpoint of its receiver;
// when every endpoint is skipped, the best-ranked one is still dialed.
enum ReceiverRouting {
    static func preferred<Endpoint: RankedEndpoint>(_ offers: [Endpoint],
                                                    skipping skipped: (Endpoint) -> Bool = { _ in false }) -> [Endpoint] {
        var best: [String: (offer: Endpoint, skipped: Bool)] = [:]
        var order: [String] = []
        for offer in offers {
            let key = offer.receiverKey
            let isSkipped = skipped(offer)
            if let previous = best[key] {
                guard isSkipped == previous.skipped ? offer.rank < previous.offer.rank : previous.skipped else { continue }
            } else {
                order.append(key)
            }
            best[key] = (offer, isSkipped)
        }
        return order.enumerated().compactMap { index, key in best[key].map { (index, $0.offer) } }
            .sorted { ($0.1.rank, $0.0) < ($1.1.rank, $1.0) }
            .map(\.1)
    }

    // A transport-level end reported by SecureTransport: no answer (a timeout),
    // an unviable path, or a POSIX error such as unreachable, refused or reset.
    // Authentication refusals are flagged apart from the reason.
    static func isPathFailure(_ reason: String) -> Bool {
        ["timed out", "unviable", "POSIX"].contains { reason.contains($0) }
    }

    // Only a move to a better-ranked endpoint of the same paired receiver may
    // overlap a connection. The receiver retires the old slot once the new
    // one authenticates.
    static func canDial(_ offer: ReceiverChoice, beside current: ReceiverChoice?) -> Bool {
        guard let current else { return true }
        return current.sessionKey == offer.sessionKey && offer.rank < current.rank
            && current.credential == offer.credential && offer.credential.peer != nil
    }

    // Whether the computer behind a session-code connection has been paired in
    // the meantime, over the network say: its offer on that link then matches a
    // stored credential.
    static func isPairedNow(_ connection: ReceiverChoice, _ offers: [ReceiverChoice]) -> Bool {
        connection.credential.peer == nil && offers.contains {
            $0.role != .update && $0.name == connection.name && $0.link == connection.link && $0.credential.peer != nil
        }
    }

    // Whether a connection leaves its endpoint for a better one. A display keeps
    // the old connection until the new one works, so it may try again once a
    // mark has lapsed. A view gives its picture up first: an endpoint that did
    // not answer is no reason for that until its path has changed.
    static func shouldMove(_ current: ReceiverChoice, to offer: ReceiverChoice,
                           unreachable: UnreachableEndpoints, now: TimeInterval) -> Bool {
        canDial(offer, beside: current) && !unreachable.contains(offer.endpointKey, now: now)
            && (offer.role == .display || !unreachable.hasFailed(offer.endpointKey))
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
    // What the receiver does (`o`): takes this Mac's picture, shows its own
    // screen to paired computers, asks them to show it now (send mode).
    var displays = true
    var sends = false
    var asksNow = false
    var updates = false
}

// An open pairing window on a LAN receiver that holds no credential of ours.
// The name comes from unauthenticated TXT data until the pairing succeeds.
struct PairingOffer: Equatable, RankedEndpoint {
    let instance: String
    let link: ReceiverLink
    let address: String
    let nonce: Data
    let receiverName: String
    let wireless: Bool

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

    func pairingOffer(matching peers: [StoredPeer]) -> PairingOffer? {
        guard link.kind == .lan, let receiverName = advertisement.pairName,
              !peers.contains(where: { $0.matches(advertisement) }) else { return nil }
        return PairingOffer(instance: name, link: link, address: address, nonce: advertisement.nonce,
                            receiverName: receiverName, wireless: advertisement.wireless)
    }

    // The receiver's screen is offered only to a paired Mac, never for the
    // cable's session code: in send mode that code is for pairing alone.
    // `remembered` (peer key of an instance -> host ID) is what this Mac was
    // told over the cable: that offer's tags do not know the new pairing yet.
    func choice(matching peers: [StoredPeer], role: SessionRole = .display,
                remembered: [String: String] = [:]) -> ReceiverChoice? {
        var paired = peers.first { $0.matches(advertisement) }
        if role != .display && role != .update, paired == nil, let hostID = remembered[ReceiverChoice.instanceKey(name)] {
            paired = peers.first { $0.hostID == hostID }
        }
        let session = link.kind == .cable ? advertisement.code.map(ReceiverChoice.Credential.session) : nil
        let credential: ReceiverChoice.Credential?
        switch role {
        case .display: credential = advertisement.displays ? paired.map { .paired($0) } ?? session : nil
        case .view: credential = advertisement.sends ? paired.map { .paired($0) } : nil
        case .pairing: credential = advertisement.sends && !advertisement.displays && paired == nil ? session : nil
        case .update: credential = advertisement.updates ? paired.map { .paired($0) } : nil
        }
        return credential.map {
            ReceiverChoice(name: name, link: link, address: address, port: DiscoveryProfile.port,
                           credential: $0, wireless: advertisement.wireless, role: role, asksNow: role == .view && advertisement.asksNow)
        }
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
    // What the receiver offers, one letter each, others are ignored. Absent or
    // `d`: a display; `s`: its screen, to paired computers; `n`: nothing
    // else (send mode, `sn`); `u`: update control, for authorized paired computers.
    static let offersKey = "o"
    private static let knownTXTKeys = Set(["pv", "n", "code", "pair", "name", wirelessKey, offersKey] + tagKeys)
    private static let tagsPerField = 15
    private static let maxTags = 32
    // Three 240-character tag fields plus pv, nonce, code, pair, name, w, o and DNS-SD length bytes.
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
            let key = pair[0].lowercased() // DNS-SD TXT keys are case-insensitive.
            // A newer receiver's extra fields do not hide it (RFC 6763 6.3).
            guard knownTXTKeys.contains(key) else { continue }
            guard pair.count == 2, fields[key] == nil else { return nil }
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
                                      wireless: fields[wirelessKey] != nil,
                                      displays: fields[offersKey]?.contains("d") ?? true,
                                      sends: fields[offersKey]?.contains("s") ?? false,
                                      asksNow: fields[offersKey]?.contains("n") ?? false,
                                      updates: fields[offersKey]?.contains("u") ?? false)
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

// Which offers are dialed: display and cable pairing while offered, paired
// update control unless refused, and a view while its switch is on. In send
// mode only a click opens the view, and only for that opening of the mode: the
// other computer can never put a window on this Mac.
struct DialPolicy {
    enum Decision: Equatable { case no, after(TimeInterval), now }

    // Session key -> openings (ReceiverChoice.opening) with a dismissed or
    // unusable view, or a refused update role. The next opening is dialed again.
    private var passedOver: [String: Set<String>] = [:]
    // Session key -> openings of send mode whose screen the person asked for.
    private var asked: [String: Set<String>] = [:]

    func wants(_ offer: ReceiverChoice, switchedOn: Bool) -> Bool {
        switch offer.role {
        case .view:
            return (offer.asksNow ? asks(offer) : switchedOn) && passedOver[offer.sessionKey] == nil
        case .update: return offer.credential.peer != nil && passedOver[offer.sessionKey] == nil
        case .display, .pairing: return true
        }
    }

    // `refused`: the credential, which only a new pairing replaces.
    func decide(_ offer: ReceiverChoice?, switchedOn: Bool, refused: Bool,
                backoff: ReconnectBackoff, now: TimeInterval) -> Decision {
        guard let offer, !refused, wants(offer, switchedOn: switchedOn) else { return .no }
        let delay = backoff.remainingDelay(for: offer.sessionKey, now: now)
        return delay > 0 ? .after(delay) : .now
    }

    mutating func passOver(_ key: String, offers: [ReceiverChoice]) {
        passedOver[key, default: []].formUnion(Self.openings(offers, of: key))
    }

    mutating func allow(_ key: String) { passedOver.removeValue(forKey: key) }

    func asks(_ offer: ReceiverChoice) -> Bool { asked[offer.sessionKey]?.contains(offer.opening) == true }

    // The person asks for this view.
    mutating func ask(_ key: String, offers: [ReceiverChoice]) {
        allow(key)
        asked[key] = Self.openings(offers, of: key)
    }

    // The offers that are there now. Returns the sessions free to be dialed
    // again. An offer that only goes away and comes back is no new opening.
    mutating func update(_ offers: [ReceiverChoice]) -> [String] {
        let free = passedOver.filter { key, old in !Self.openings(offers, of: key).isSubset(of: old) }.map(\.key)
        free.forEach { allow($0) }
        return free
    }

    private static func openings(_ offers: [ReceiverChoice], of key: String) -> Set<String> {
        Set(offers.lazy.filter { $0.sessionKey == key }.map(\.opening))
    }
}

// An authenticated reload promises that the broker will publish again. Wait for
// its new nonce, not for a guessed startup time. A small grace period gives the
// Mac's display teardown time to settle; it is not a host readiness check.
struct ReloadRedial {
    static let detail = "Reconnecting…"
    static let grace: TimeInterval = 0.3
    let previousPublications: Set<Data>
    let noticedAt: TimeInterval

    func isFresh(_ publication: Data?) -> Bool {
        publication.map { !previousPublications.contains($0) } ?? false
    }

    func decide(publication: Data?, now: TimeInterval) -> DialPolicy.Decision {
        guard isFresh(publication) else { return .no }
        let remaining = noticedAt + Self.grace - now
        return remaining > 0 ? .after(remaining) : .now
    }
}

// Receivers in send mode, by session key, from their last offer. When it goes away the mode was left, unless its link went with
// it; a check of the links made after that decides. Without its link the view
// waits for the next offer.
struct SendModes {
    private struct Links { var offered: Set<UInt32> = [], gone: Set<UInt32> = [] }
    private var asked: [String: Links] = [:]

    func asks(_ key: String) -> Bool { asked[key] != nil }

    // The view offers that are there now. True when the links have to be checked.
    mutating func update(_ offers: [ReceiverChoice]) -> Bool {
        let current = Dictionary(grouping: offers, by: \.sessionKey)
        for (key, links) in asked where current[key] == nil {
            asked[key] = Links(gone: links.gone.union(links.offered))
        }
        for (key, offers) in current {
            let links = offers.filter(\.asksNow).map(\.link.index)
            asked[key] = links.isEmpty ? nil : Links(offered: Set(links))
        }
        return asked.values.contains { !$0.gone.isEmpty }
    }

    mutating func checked(linksUp: Set<UInt32>) {
        for (key, links) in asked where !links.gone.isEmpty {
            asked[key] = links.gone.isDisjoint(with: linksUp) ? Links() : nil
        }
    }
}

// Endpoints (link and address) whose path did not carry a connection. A mark
// lasts until its advertisement goes away, the link topology changes, or the
// longest reconnect backoff passes; that the endpoint failed is remembered
// until one of the first two.
struct UnreachableEndpoints {
    static let lifetime = ReconnectBackoff.maxDelay

    private var markedAt: [String: TimeInterval] = [:]
    private var failed = Set<String>()

    mutating func mark(_ endpoint: String, now: TimeInterval) {
        markedAt[endpoint] = now
        failed.insert(endpoint)
    }

    func hasFailed(_ endpoint: String) -> Bool { failed.contains(endpoint) }

    func contains(_ endpoint: String, now: TimeInterval) -> Bool {
        markedAt[endpoint].map { now - $0 < Self.lifetime } ?? false
    }

    // Drops expired marks and marks of endpoints no longer advertised; true when any was dropped.
    mutating func prune(advertised: Set<String>, now: TimeInterval) -> Bool {
        failed.formIntersection(advertised)
        let count = markedAt.count
        markedAt = markedAt.filter { advertised.contains($0.key) && now - $0.value < Self.lifetime }
        return markedAt.count != count
    }

    mutating func removeAll() {
        markedAt.removeAll()
        failed.removeAll()
    }

    var nextExpiry: TimeInterval? { markedAt.values.min().map { $0 + Self.lifetime } }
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
