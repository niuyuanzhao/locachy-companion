// SPDX-License-Identifier: GPL-3.0-or-later
// Pure fixtures: no interface enumeration, discovery, UI, TCC or Mac session.
import Darwin
import dnssd
import Foundation
import Network
import Security

@main
enum ConnectionTests {
    static var failures = 0
    static func check(_ value: Bool, _ name: String) {
        print("\(value ? "PASS" : "FAIL"): \(name)")
        if !value { failures += 1 }
    }
    static func txt(_ fields: [String]) -> Data {
        fields.reduce(into: Data()) { result, field in
            let bytes = Array(field.utf8); result.append(UInt8(bytes.count)); result.append(contentsOf: bytes)
        }
    }
    static func interface(_ name: String, _ index: UInt32, bridge: Bool = false, ready: Bool = true, carrierActive: Bool = true) -> LinkInterfaces.Interface {
        LinkInterfaces.Interface(name: name, index: index, bridge: bridge, ready: ready, carrierActive: carrierActive)
    }
    static func main() {
        let physical = [interface("wiredA", 4), interface("wiredB", 7), interface("wifi", 8)]
        let one = LinkInterfaces.classify(physical, thunderbolt: ["wiredA"], members: [:])
        check(one.links == [CableLink(name: "wiredA", index: 4, bridged: false)], "accepts only the verified Thunderbolt IP driver, not ordinary wired or Wi-Fi")
        let ports = physical + [interface("ipnet", 20, bridge: true)]
        let bridge = LinkInterfaces.classify(ports, thunderbolt: ["wiredA", "wiredB"], members: ["ipnet": ["wiredA", "wiredB"]])
        check(bridge.links == [CableLink(name: "ipnet", index: 20, bridged: true)], "uses the effective IP bridge and suppresses its member ports without naming assumptions")
        let withVMBridges = ports + [interface("vmenet0", 27), interface("bridge100", 28, bridge: true)]
        let ignoredVM = LinkInterfaces.classify(withVMBridges, thunderbolt: ["wiredA", "wiredB"],
                                                members: ["ipnet": ["wiredA", "wiredB"], "bridge100": ["vmenet0"]])
        check(ignoredVM.links == [CableLink(name: "ipnet", index: 20, bridged: true)] && ignoredVM.isCertain,
              "ignores unrelated non-Thunderbolt VM bridges")
        let unreadableVM = LinkInterfaces.classify(withVMBridges, thunderbolt: ["wiredA", "wiredB"],
                                                   members: ["ipnet": ["wiredA", "wiredB"]])
        let ipnetLink = CableLink(name: "ipnet", index: 20, bridged: true)
        check(unreadableVM.links == [ipnetLink]
              && unreadableVM.activePorts == ["wiredA", "wiredB"]
              && unreadableVM.complete
              && unreadableVM.undetermined == ["bridge100"]
              && !unreadableVM.isCertain
              && unreadableVM.determines(ipnetLink)
              && !unreadableVM.isLost(ipnetLink),
              "does not let an unreadable unrelated bridge poison a verified Thunderbolt bridge")
        let mixed = LinkInterfaces.classify(ports, thunderbolt: ["wiredA"], members: ["ipnet": ["wiredA", "wiredB"]])
        check(mixed.links.isEmpty && mixed.isCertain, "rejects a bridge mixed with ordinary Ethernet and never bypasses through a member")
        let unreadableAll = LinkInterfaces.classify(ports, thunderbolt: ["wiredA", "wiredB"], members: [:])
        check(unreadableAll.links.isEmpty
              && !unreadableAll.isCertain
              && !unreadableAll.determines(ipnetLink)
              && !unreadableAll.isLost(ipnetLink)
              && !unreadableAll.isLost(CableLink(name: "wiredA", index: 4, bridged: false)),
              "fails closed for dialing when bridge membership cannot be inspected without reporting the link lost")
        let failedInspect = LinkSnapshot(links: [], message: "Cannot read the network interface list.", complete: false)
        check(!failedInspect.isCertain && !failedInspect.determines(ipnetLink) && !failedInspect.isLost(ipnetLink),
              "treats an incomplete inspection snapshot as unknown rather than lost")
        check(LinkInterfaces.classify([interface("wiredA", 4, ready: false)], thunderbolt: ["wiredA"], members: [:]).links.isEmpty,
              "waits for carrier and link-local IPv6 instead of dialing a down link")
        let bridgeAllUnplugged = [
            interface("wiredA", 4, ready: false, carrierActive: false),
            interface("wiredB", 7, ready: false, carrierActive: false),
            interface("ipnet", 20, bridge: true, ready: true, carrierActive: true)
        ]
        let unpluggedSnap = LinkInterfaces.classify(bridgeAllUnplugged, thunderbolt: ["wiredA", "wiredB"],
                                                    members: ["ipnet": ["wiredA", "wiredB"]])
        check(unpluggedSnap.links.isEmpty && unpluggedSnap.activePorts.isEmpty
              && unpluggedSnap.isCertain && unpluggedSnap.isLost(ipnetLink),
              "treats a bridge as offline and lost when all Thunderbolt member ports have no physical carrier")
        let bridgeOneActive = [
            interface("wiredA", 4, ready: false, carrierActive: true),
            interface("wiredB", 7, ready: false, carrierActive: false),
            interface("ipnet", 20, bridge: true, ready: true, carrierActive: true)
        ]
        let oneActiveSnap = LinkInterfaces.classify(bridgeOneActive, thunderbolt: ["wiredA", "wiredB"],
                                                    members: ["ipnet": ["wiredA", "wiredB"]])
        check(oneActiveSnap.links == [CableLink(name: "ipnet", index: 20, bridged: true)]
              && oneActiveSnap.activePorts == ["wiredA"],
              "accepts a Thunderbolt bridge and reports activePorts once a member has carrier")
        let multiPeerSnap = LinkSnapshot(
            links: [ipnetLink],
            message: "Thunderbolt link ready.",
            activePorts: ["wiredA"],
            activeConnections: [101],
            multiPeerPorts: ["wiredA": PeerPortCounts(active: 1, inactive: 1)]
        )
        check(multiPeerSnap.activeConnections == [101]
              && multiPeerSnap.multiPeerPorts["wiredA"]?.total == 2
              && multiPeerSnap.multiPeerPorts["wiredA"]?.inactive == 1,
              "records per-port active/inactive ThunderboltIP peer counts on shared dock ports")
        check(LinkInterfaces.classify([interface("wiredA", 4, ready: true, carrierActive: false)],
                                      thunderbolt: ["wiredA"], members: [:]).links.isEmpty,
              "ignores a standalone Thunderbolt port without active hardware carrier")
        let snapshot = Data("ipnet: flags=8863<UP>\n\tmember: wiredA flags=3<LEARNING,DISCOVER>\n\tmember: wiredB flags=3\n".utf8)
        check((try? LinkInterfaces.bridgeMembers(snapshot, interface: "ipnet", known: ["wiredA", "wiredB"])) == ["wiredA", "wiredB"],
              "parses bounded read-only ifconfig bridge output")
        check((try? LinkInterfaces.bridgeMembers(snapshot, interface: "other", known: ["wiredA", "wiredB"])) == nil,
              "rejects output for another bridge")
        check((try? LinkInterfaces.bridgeMembers(snapshot, interface: "ipnet", known: ["wiredA"])) == nil,
              "rejects members not in the kernel interface list")
        check((try? LinkInterfaces.bridgeMembers(Data(repeating: 65, count: 65537), interface: "ipnet", known: [])) == nil,
              "rejects oversized bridge output")
        let sampleCode = "AAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AA"
        let nonce = "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"
        let required = ["pv=4", "n=\(nonce)"]
        let tagHex = "9f79e655e8511fb1" // HMAC over the above nonce with an all-ones PSK.
        let tag = Wire.decodeHex(tagHex)
        let codeField = "code=\(sampleCode)"
        check(DiscoveryProfile.parseTXT(txt(required))?.nonce == Data((240..<256).map(UInt8.init)),
              "accepts pv=4 with a 16-byte lowercase nonce and no optional fields")
        let both = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)", codeField]))
        check(both?.code == sampleCode && both?.tags.first == tag,
              "accepts a pv=4 record with tags and a grouped cable code")
        let packed = (0..<32).map { String(format: "%016x", $0) }
        let full = ["t0=" + packed[0..<15].joined(), "t1=" + packed[15..<30].joined(), "t2=" + packed[30..<32].joined()]
        let fullTXT = txt(required + full + [codeField])
        check(fullTXT.count > 512 && DiscoveryProfile.parseTXT(fullTXT)?.tags.count == 32,
              "accepts all 32 tags across three TXT fields, beyond the old 512-byte limit")
        check(DiscoveryProfile.parseTXT(Data(repeating: 0, count: DiscoveryProfile.maxTXTBytes + 1)) == nil,
              "rejects TXT above the record size limit")
        for field in ["hostid=0123456789abcdef", "paired=1", "extended=1", "t3=\(tagHex)", "extra=1"] {
            check(DiscoveryProfile.parseTXT(txt(required + [field])) == nil
                  && DiscoveryProfile.parseTXT(txt(required + [field]), link: .lan) == nil,
                  "rejects unsupported TXT field \(field)")
        }
        let window = required + ["pair=1", "name=Desk A"]
        check(DiscoveryProfile.parseTXT(txt(window), link: .lan)?.pairName == "Desk A",
              "reads an open LAN pairing window and its unverified receiver name")
        let cableWindow = DiscoveryProfile.parseTXT(txt(window + [codeField]))
        check(cableWindow != nil && cableWindow?.pairName == nil && cableWindow?.code == sampleCode,
              "never offers pairing over the cable while keeping its session code")
        for (fields, reason) in [
            (required + ["pair=1"], "pair without name"),
            (required + ["name=Desk"], "name without pair"),
            (required + ["pair=2", "name=Desk"], "a pair value other than 1"),
            (required + ["pair=1", "name="], "an empty receiver name"),
            (required + ["pair=1", "name=" + String(repeating: "n", count: 65)], "a 65-byte receiver name"),
            (window + ["PAIR=1"], "a duplicate pair key"),
        ] {
            check(DiscoveryProfile.parseTXT(txt(fields), link: .lan) == nil, "rejects a LAN pairing window with \(reason)")
        }
        check(DiscoveryProfile.parseTXT(txt(required), link: .lan)?.wireless == false
              && DiscoveryProfile.parseTXT(txt(required + ["w=1"]), link: .lan)?.wireless == true
              && DiscoveryProfile.parseTXT(txt(required + ["W=1"]), link: .lan)?.wireless == true,
              "reads w=1 as a publication on the receiver's wireless interface; absent means wired")
        check(DiscoveryProfile.parseTXT(txt(required + ["w=1"])) == nil
              && DiscoveryProfile.parseTXT(txt(required + ["w=1", codeField])) == nil,
              "rejects w on the cable, which never carries it")
        for (fields, reason) in [
            (required + ["w=0"], "w=0"),
            (required + ["w="], "an empty w"),
            (required + ["w=yes"], "a w value other than 1"),
            (required + ["w=1", "W=1"], "a duplicate w key"),
        ] {
            check(DiscoveryProfile.parseTXT(txt(fields), link: .lan) == nil, "rejects a LAN advertisement with \(reason)")
        }
        for (fields, reason) in [
            (["pv=3", "n=\(nonce)", codeField], "legacy pv=3"),
            (["pv=4", codeField], "missing nonce"),
            (["n=\(nonce)"], "missing pv"),
            (["pv=4", "n=\(nonce.uppercased())"], "uppercase nonce"),
            (["pv=4", "n=1234"], "short nonce"),
            (required + ["N=\(nonce)"], "case-insensitive duplicate key"),
            (required + ["t0=\(tagHex.uppercased())"], "uppercase tag"),
            (required + ["t0=1234"], "partial tag"),
            (required + ["t0="], "empty tag field"),
            (required + ["t0=" + String(repeating: tagHex, count: 16)], "16 tags in one field"),
            (required + ["t1=\(tagHex)"], "missing preceding tag field"),
            (required + ["t0=\(tagHex)", "t1=\(tagHex)"], "unfilled preceding tag field"),
            (required + [full[0], full[1], full[2] + tagHex], "33 tags"),
            (required + ["code=INVALID"], "invalid base32 code"),
        ] {
            check(DiscoveryProfile.parseTXT(txt(fields)) == nil, "rejects \(reason)")
        }
        check(DiscoveryProfile.parseTXT(Data([9, 65])) == nil, "rejects truncated discovery TXT")
        check(!DiscoveryProfile.validName("bad\nreceiver"), "rejects control characters in a receiver label")
        var addr = sockaddr_in6()
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_scope_id = 4
        _ = "fe80::1234".withCString { inet_pton(AF_INET6, $0, &addr.sin6_addr) }
        check(DiscoveryProfile.address(addr, on: 4) == "fe80::1234", "accepts link-local IPv6 on the discovered interface")
        check(DiscoveryProfile.address(addr, on: 7) == nil, "rejects an address from another interface")
        _ = "2001:db8::1".withCString { inet_pton(AF_INET6, $0, &addr.sin6_addr) }
        check(DiscoveryProfile.address(addr, on: 4) == nil, "rejects global IPv6 advertisements")
        let link = CableLink(name: "wiredA", index: 4, bridged: false).receiverLink
        let lanLink = ReceiverLink(name: "wifi", index: 8, kind: .lan)
        let hostID = "host-aaaaaaaa"
        let peer = StoredPeer(hostID: hostID, displayName: "Receiver", identity: "locachy-peer-legacy",
                              pskBase32: "77777777777777777777777774", createdAt: "", lastUsedAt: "")
        let wrongPeer = StoredPeer(hostID: hostID, displayName: "Receiver", identity: peer.identity,
                                   pskBase32: "AAAAAAAAAAAAAAAAAAAAAAAAAA", createdAt: "", lastUsedAt: "")
        if let both, let pairedOnly = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)"])) {
            check(PSKDerivation.discoveryTag(psk: Data(repeating: 0xff, count: 16), nonce: both.nonce) == tag,
                  "derives the expected HMAC-SHA256 discovery tag")
            let resolved = ResolvedReceiver(name: hostID, link: link, address: "fe80::1", advertisement: both)
            let paired = resolved.choice(matching: [peer])
            let code = resolved.choice(matching: [wrongPeer])
            check(paired?.credential == .paired(peer) && code?.credential == .session(sampleCode),
                  "prefers a tag-matched credential; neither instance name nor address selects a stored key")
            check(paired?.peerKey == "paired:\(hostID)" && code?.peerKey == "instance:\(hostID)",
                  "keeps stored host IDs and mDNS instance names in separate key spaces")
            check(resolved.choice(matching: []) == code,
                  "re-matches the same advertisement to the cable code after forgetting the peer")
            let noCode = ResolvedReceiver(name: "LOCachy-a", link: link, address: "fe80::1", advertisement: pairedOnly)
            check(noCode.choice(matching: []) == nil && noCode.choice(matching: [peer])?.peerKey == paired?.peerKey,
                  "retains an unmatched advertisement and makes it eligible after import; matches by peer across instance names")
            let rotated = DiscoveryAdvertisement(nonce: Data(count: 16), tags: pairedOnly.tags, code: nil)
            check(!peer.matches(rotated), "rejects a discovery tag made for a different nonce")
        } else {
            check(false, "parse fixtures for credential matching")
        }

        if let lanAdvertisement = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)", "code=INVALID"]), link: .lan),
           let both {
            let lan = ResolvedReceiver(name: "network-instance", link: lanLink, address: "fe80::2", advertisement: lanAdvertisement)
            let cable = ResolvedReceiver(name: "cable-instance", link: link, address: "fe80::1", advertisement: both)
            check(lanAdvertisement.code == nil && lan.choice(matching: [wrongPeer]) == nil,
                  "LAN ignores the code value and rejects a non-matching credential")
            if let codeOnly = DiscoveryProfile.parseTXT(txt(required + [codeField]), link: .lan) {
                let unmatched = ResolvedReceiver(name: "code-only", link: lanLink, address: "fe80::3", advertisement: codeOnly)
                check(codeOnly.code == nil && unmatched.choice(matching: [peer]) == nil,
                      "a valid cable code cannot admit a LAN receiver without a matching tag")
            } else { check(false, "parse a LAN advertisement with a valid but ignored code") }
            if let lanOffer = lan.choice(matching: [peer]), let cableOffer = cable.choice(matching: [peer]) {
                check(ReceiverRouting.preferred([lanOffer, cableOffer]) == [cableOffer]
                      && ReceiverRouting.preferred([cableOffer, lanOffer]) == [cableOffer],
                      "chooses a single cable offer for the matched receiver independent of discovery order")
                check(ReceiverRouting.canDial(cableOffer, beside: lanOffer)
                      && !ReceiverRouting.canDial(cableOffer, beside: cableOffer),
                      "allows only cable handoff beside the existing LAN slot")
                check(!ReceiverRouting.canDial(lanOffer, beside: cableOffer)
                      && ReceiverRouting.preferred([lanOffer, cableOffer]) == [cableOffer],
                      "does not redial LAN while the paired cable is connected or advertised")
                check(ReceiverRouting.preferred([lanOffer]) == [lanOffer]
                      && ReceiverRouting.canDial(lanOffer, beside: nil),
                      "can dial the matched LAN offer after cable connection and advertisement are gone")
                let otherPeer = StoredPeer(hostID: "host-bbbbbbbb", displayName: "Other", identity: peer.identity,
                                           pskBase32: peer.pskBase32, createdAt: "", lastUsedAt: "")
                // The receiver publishes its wireless interface under its own instance
                // and host name with w=1, carrying the same nonce and tags.
                if let wirelessAdvertisement = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)", "w=1"]), link: .lan),
                   let wirelessOffer = ResolvedReceiver(name: "wireless-instance", link: lanLink, address: "fe80::5",
                                                        advertisement: wirelessAdvertisement).choice(matching: [peer]),
                   let otherWireless = ResolvedReceiver(name: "other-instance", link: lanLink, address: "fe80::6",
                                                        advertisement: wirelessAdvertisement).choice(matching: [otherPeer]) {
                    check(cableOffer.rank == .cable && lanOffer.rank == .wiredLAN && wirelessOffer.rank == .wirelessLAN
                          && wirelessOffer.peerKey == lanOffer.peerKey && wirelessOffer.id != lanOffer.id,
                          "two publications under different instance names on one link are one paired receiver by its credential tag, ranked cable, wired LAN, wireless LAN")
                    check(ReceiverRouting.preferred([wirelessOffer, lanOffer]) == [lanOffer]
                          && ReceiverRouting.preferred([lanOffer, wirelessOffer]) == [lanOffer]
                          && ReceiverRouting.preferred([wirelessOffer, lanOffer, cableOffer]) == [cableOffer],
                          "dials the best-ranked endpoint of one receiver independent of discovery order")
                    check(ReceiverRouting.preferred([otherWireless, wirelessOffer, lanOffer]) == [lanOffer, otherWireless],
                          "orders receivers by the rank of their best endpoint within the dial cap")
                    check(ReceiverRouting.canDial(lanOffer, beside: wirelessOffer)
                          && ReceiverRouting.canDial(cableOffer, beside: wirelessOffer)
                          && !ReceiverRouting.canDial(wirelessOffer, beside: lanOffer)
                          && !ReceiverRouting.canDial(wirelessOffer, beside: cableOffer)
                          && !ReceiverRouting.canDial(otherWireless, beside: lanOffer),
                          "moves a connection to a better-ranked endpoint of the same receiver, never to a worse one")
                    check(ReceiverRouting.preferred([wirelessOffer]) == [wirelessOffer]
                          && ReceiverRouting.canDial(wirelessOffer, beside: nil),
                          "falls back to the wireless endpoint only once the better ones and their connection are gone")
                } else { check(false, "resolve matched wireless LAN fixture offers") }
            } else { check(false, "resolve matched cable and LAN fixture offers") }
        } else { check(false, "parse LAN TXT containing an ignored code") }
        if let windowAdvertisement = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)", "pair=1", "name=Desk A"]), link: .lan) {
            let open = ResolvedReceiver(name: "pair-instance", link: lanLink, address: "fe80::4", advertisement: windowAdvertisement)
            let offer = open.pairingOffer(matching: [wrongPeer])
            check(offer?.receiverName == "Desk A" && offer?.nonce == windowAdvertisement.nonce
                  && offer?.key == "pair:\(nonce)" && open.choice(matching: [wrongPeer]) == nil,
                  "offers pairing for an open LAN window without a matching credential, keyed apart from stored peers")
            let otherLink = ReceiverLink(name: "wired2", index: 9, kind: .lan)
            if let wirelessWindow = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)", "pair=1", "name=Desk A", "w=1"]),
                                                              link: .lan),
               let otherWindow = DiscoveryProfile.parseTXT(txt(["pv=4", "n=000102030405060708090a0b0c0d0e0f", "pair=1", "name=Desk B"]),
                                                           link: .lan),
               let wiredOffer = offer,
               let wirelessOffer = ResolvedReceiver(name: "pair-instance-wireless", link: lanLink, address: "fe80::7",
                                                    advertisement: wirelessWindow).pairingOffer(matching: [wrongPeer]),
               let otherOffer = ResolvedReceiver(name: "pair-instance", link: otherLink, address: "fe80::8",
                                                 advertisement: otherWindow).pairingOffer(matching: [wrongPeer]) {
                check(wirelessOffer.key == wiredOffer.key && wiredOffer.rank == .wiredLAN && wirelessOffer.rank == .wirelessLAN
                      && ReceiverRouting.preferred([wirelessOffer, wiredOffer]) == [wiredOffer]
                      && ReceiverRouting.preferred([wiredOffer, wirelessOffer]) == [wiredOffer],
                      "two publications with different instance names and the same nonce are one pairing offer, at the endpoint without w")
                check(otherOffer.key != wiredOffer.key
                      && ReceiverRouting.preferred([wirelessOffer, otherOffer, wiredOffer]) == [wiredOffer, otherOffer],
                      "an instance name never makes two offers with different nonces one receiver")
            } else { check(false, "parse wireless and second LAN pairing windows") }
            check(open.pairingOffer(matching: [peer]) == nil && open.choice(matching: [peer])?.peerKey == "paired:\(hostID)",
                  "a stored credential that matches the window's tags connects instead of pairing again")
            let overCable = ResolvedReceiver(name: "pair-instance", link: link, address: "fe80::4",
                                             advertisement: DiscoveryAdvertisement(nonce: windowAdvertisement.nonce, tags: [],
                                                                                   code: nil, pairName: "Desk A"))
            check(overCable.pairingOffer(matching: []) == nil, "never offers pairing on a cable link")
        } else { check(false, "parse a LAN pairing window with tags") }

        let lanParameters = SecureTransport.lanParameters(key: Data(count: 16), identity: "fixture", queue: .main)
        let pairingParameters = SecureTransport.pairingParameters()
        for (parameters, name) in [(lanParameters, "LAN"), (pairingParameters, "Pairing")] {
            let prohibited = parameters.prohibitedInterfaceTypes ?? []
            check(prohibited.contains(.cellular) && prohibited.contains(.loopback) && prohibited.contains(.other)
                  && !prohibited.contains(.wifi) && !prohibited.contains(.wiredEthernet)
                  && parameters.prohibitExpensivePaths && !parameters.includePeerToPeer
                  && parameters.multipathServiceType == .disabled,
                  "\(name) parameters prohibit cellular, loopback, VPN/other and expensive paths without excluding Wi-Fi or Ethernet")
        }
        let usesTLS = { (parameters: NWParameters) in
            parameters.defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options }
        }
        check(usesTLS(lanParameters) && !usesTLS(pairingParameters),
              "pairing frames travel over plain TCP while sessions use TLS")

        // Discovery error classification & reconnect backoff tests
        check(DiscoveryErrorClassifier.isPolicyDenied(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
              && DiscoveryErrorClassifier.isPolicyDenied(DNSServiceErrorType(kDNSServiceErr_NotPermitted))
              && !DiscoveryErrorClassifier.isPolicyDenied(DNSServiceErrorType(kDNSServiceErr_BadInterfaceIndex))
              && !DiscoveryErrorClassifier.isPolicyDenied(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))
              && !DiscoveryErrorClassifier.isPolicyDenied(DNSServiceErrorType(kDNSServiceErr_Timeout)),
              "distinguishes Local Network policy denials from transient DNS-SD hotplug errors")

        check(!SecureTransport.isAuthFailure(tlsStatus: errSSLTransportReset)
              && !SecureTransport.isAuthFailure(tlsStatus: errSSLNetworkTimeout)
              && !SecureTransport.isAuthFailure(tlsStatus: errSSLClosedAbort)
              && !SecureTransport.isAuthFailure(tlsStatus: errSSLConnectionRefused)
              && SecureTransport.isAuthFailure(tlsStatus: errSSLUnknownPSKIdentity)
              && SecureTransport.isAuthFailure(tlsStatus: errSSLPeerBadRecordMac)
              && SecureTransport.isAuthFailure(tlsStatus: errSSLPeerHandshakeFail),
              "treats transport-level TLS errors as transient cable drops rather than permanent auth failures")

        var backoff = ReconnectBackoff()
        check(backoff.canAttempt("peer-a", now: 100.0), "ReconnectBackoff allows immediate first attempt")
        let d1 = backoff.recordFailure(for: "peer-a", now: 100.0)
        let d2 = backoff.recordFailure(for: "peer-a", now: 102.0)
        let d3 = backoff.recordFailure(for: "peer-a", now: 106.0)
        let d4 = backoff.recordFailure(for: "peer-a", now: 112.0)
        let d5 = backoff.recordFailure(for: "peer-a", now: 124.0)
        let d6 = backoff.recordFailure(for: "peer-a", now: 148.0)
        check(d1 == 1.5 && d2 == 3.0 && d3 == 6.0 && d4 == 12.0 && d5 == 24.0 && d6 == 30.0
              && !backoff.canAttempt("peer-a", now: 150.0)
              && backoff.canAttempt("peer-a", now: 178.0)
              && backoff.canAttempt("peer-b", now: 150.0),
              "ReconnectBackoff grows exponentially per peer up to 30s without blocking other peers")
        backoff.reset(for: "peer-a")
        check(backoff.canAttempt("peer-a", now: 150.0) && backoff.failureCount(for: "peer-a") == 0,
              "ReconnectBackoff resets immediately on replug or successful connect")

        check(ReceiverDisplayName.preferred(
            activeLabel: "LOCachy-alpha-node",
            rememberedLabel: "LOCachy-old",
            storedName: "Stored",
            advertisedName: "LOCachy-0000000000000001",
            fallbackKey: "key1"
        ) == "LOCachy-alpha-node",
              "ReceiverDisplayName prefers active authenticated displayLabel over random mDNS name")
        check(ReceiverDisplayName.preferred(
            activeLabel: nil,
            rememberedLabel: "LOCachy-beta-node",
            storedName: nil,
            advertisedName: "LOCachy-0000000000000002",
            fallbackKey: "key2"
        ) == "LOCachy-beta-node",
              "ReceiverDisplayName keeps the remembered display label while redialing")
        check(ReceiverDisplayName.preferred(
            activeLabel: nil,
            rememberedLabel: nil,
            storedName: "LOCachy-alpha-node",
            advertisedName: "LOCachy-0000000000000001",
            fallbackKey: "key1"
        ) == "LOCachy-alpha-node",
              "ReceiverDisplayName uses stored paired displayName before session connects")
        check(ReceiverDisplayName.preferred(
            activeLabel: "  ",
            rememberedLabel: nil,
            storedName: "",
            advertisedName: "LOCachy-0000000000000001",
            fallbackKey: "key1"
        ) == "LOCachy-0000000000000001",
              "ReceiverDisplayName falls back to advertised service name when no hostname is known")

        // PeerStore tests (isolated in a temporary directory)
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("locachy-peerstore-\(UUID().uuidString)", isDirectory: true)
        let storeFile = tmpDir.appendingPathComponent("peers.json", isDirectory: false)
        let store = PeerStore(fileURL: storeFile)
        check(store.all().isEmpty, "PeerStore starts empty when backing file does not exist")

        let token = "locachy-pair://v1?host=x1yoga-01234567&id=locachy-peer-macbook&code=77777-77777-7777-7777-7777-7774&name=X1%20Yoga"
        do {
            let parsed = try PeerStore.parsePairingToken(token)
            check(parsed.hostID == "x1yoga-01234567"
                  && parsed.identity == "locachy-peer-macbook"
                  && parsed.displayName == "X1 Yoga"
                  && parsed.pskBase32 == "77777777777777777777777774",
                  "PeerStore.parsePairingToken extracts host, identity, displayName, and canonical base32 PSK")
            try store.save(parsed)
            let reloaded = PeerStore(fileURL: storeFile)
            let found = reloaded.lookup(hostID: "x1yoga-01234567")
            check(found?.identity == "locachy-peer-macbook" && found?.pskBase32 == "77777777777777777777777774",
                  "PeerStore persists and reloads stored peers atomically")
            var st = stat()
            let statOK = storeFile.path.withCString { Darwin.lstat($0, &st) == 0 }
            var dirSt = stat()
            let dirStatOK = tmpDir.path.withCString { Darwin.lstat($0, &dirSt) == 0 }
            check(statOK && (st.st_mode & 0o777) == 0o600 && dirStatOK && (dirSt.st_mode & 0o777) == 0o700,
                  "PeerStore enforces 0700 directory and 0600 file permissions")
            let removed = try reloaded.remove(hostID: "x1yoga-01234567")
            check(removed && reloaded.lookup(hostID: "x1yoga-01234567") == nil,
                  "PeerStore removes stored peers cleanly")
        } catch {
            check(false, "PeerStore save/reload/remove: \(error)")
        }
        check((try? PeerStore.parsePairingToken("https://example.com/?host=x1yoga-01234567&id=peer&code=\(sampleCode)")) == nil,
              "PeerStore rejects non-locachy-pair scheme")
        check((try? PeerStore.parsePairingToken("locachy-pair://v1?host=bad&id=peer&code=\(sampleCode)")) == nil,
              "PeerStore rejects short hostid in pairing token")
        check((try? PeerStore.parsePairingToken("locachy-pair://v1?host=x1yoga-01234567&id=peer&code=INVALID")) == nil,
              "PeerStore rejects invalid base32 PSK in pairing token")
        check((try? PeerStore.parsePairingToken("locachy-pair://v1?host=x1yoga-01234567&id=peer&code=\(sampleCode)&evil=1")) == nil,
              "PeerStore rejects unknown parameters in pairing token")
        let bundleJSON = #"{"version":1,"host_id":"0123456789abcdef0123456789abcdef","extdisplay_identity":"locachy-peer-aabbccddeeff0011","extdisplay_code":"7777-7777-7777-7777-7777-7777-74","name":"Desktop Node"}"#
        let bundleB64 = Data(bundleJSON.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        do {
            let fromBundle = try PeerStore.parsePairingToken("locachy-pair-v1:" + bundleB64)
            check(fromBundle.hostID == "0123456789abcdef0123456789abcdef" &&
                  fromBundle.identity == "locachy-peer-aabbccddeeff0011" &&
                  fromBundle.pskBase32 == "77777777777777777777777774" &&
                  fromBundle.displayName == "Desktop Node",
                  "PeerStore parses locachy-pair-v1 base64url bundle token")
        } catch {
            check(false, "PeerStore.parsePairingToken bundle: \(error)")
        }

        let grant: [String: Any] = ["result": "paired", "host": "0123456789abcdef0123456789abcdef",
                                    "peer": "00112233445566778899aabbccddeeff",
                                    "psk": "ffffffffffffffffffffffffffffffff", "name": "Desk  A"]
        do {
            let result = try PairingResult(grant, marker: ("result", "paired"))
            let saved = try store.save(result)
            let found = PeerStore(fileURL: storeFile).lookup(hostID: "0123456789abcdef0123456789abcdef")
            check(saved == found && found?.identity == "locachy-peer-00112233445566778899aabbccddeeff"
                  && found?.pskBase32 == "77777777777777777777777774" && found?.displayName == "Desk A",
                  "stores a code pairing or remember result like an imported token")
            var restricted = grant
            restricted["extra"] = "1"
            check((try? PairingResult(restricted, marker: ("result", "paired"))) == nil
                  && (try? PairingResult(grant, marker: ("type", "remembered"))) == nil,
                  "refuses a granted credential with extra fields or the wrong marker")
        } catch {
            check(false, "PeerStore pairing result: \(error)")
        }
        check(!PeerStore(fileURL: storeFile).rememberName.isEmpty, "answers remember with a name when it can store credentials")

        try? FileManager.default.removeItem(at: tmpDir)
        exit(failures == 0 ? 0 : 1)
    }
}
