// SPDX-License-Identifier: GPL-3.0-or-later
// Pure fixtures: no interface enumeration, discovery, UI, TCC or Mac session.
import CryptoKit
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
    static func updateStateTests() {
        let fingerprint = String(repeating: "A", count: 40)
        let trust = "sudo /usr/local/bin/locachy-build --trust-key \(fingerprint)"
        let provider = "sudo /usr/local/bin/locachy-build --set-provider virtual PACKAGE"
        let fields: [String: Any] = [
            "type": "state", "phase": "idle", "summary": "Ready to check for updates", "detail": "",
            "locked": true, "pendingCount": 0, "canReload": true, "canCancel": false,
            "stalePrograms": "programA", "restartWhy": "kernel", "kernel": "old new",
            "method": "reboot", "methodReason": "reason", "blockers": "program:term", "trustCommand": trust,
            "trustKeys": [["package": "pkg", "fingerprint": fingerprint, "origin": "example", "owner": "Owner"]],
            "choices": [["capability": "virtual", "spec": "virtual>=2", "options": ["pkg", "other"], "command": provider]]
        ]
        func decode(_ fields: [String: Any]) -> UpdateHostState? {
            try? UpdateHostState.parse(Wire.json(fields))
        }
        let state = decode(fields)
        check(state?.canLog == false, "an older host does not advertise log output")
        var logging = fields
        logging["canLog"] = true
        check(decode(logging)?.canLog == true, "a host can advertise log output")
        logging["canLog"] = false
        check(decode(logging)?.canLog == false, "a host can explicitly disable log output")
        logging["canLog"] = 1
        check(decode(logging) == nil, "log capability must be a boolean")
        check(state?.canStartUpdate == true && state?.canReload == true && state?.locked == true
              && state?.summary == "Ready to check for updates" && state?.blockers == "program:term",
              "an authorized idle host may check, update, and fast-reload without a cached plan")
        check(state?.trustCommand == trust && state?.trustKeys.first?.fingerprint == fingerprint
              && state?.choices.first?.options == ["pkg", "other"] && state?.choices.first?.command == provider,
              "decodes the complete trust and provider details without modifying host commands")
        for (raw, formatted) in [
            ("", ""),
            ("compute:env-dev (1 SSH; GPU active),ssh:sessions,program:term,job:,tunnel:x",
             "compute environment env-dev (1 SSH; GPU active), SSH session (sessions), program term, a system job, tunnel:x"),
            ("compute:env-dev (4 detached)", "compute environment env-dev (4 detached)"),
            ("program:foot,,compute:vm-a", "program foot, compute environment vm-a"),
            ("job:update,handover:screen,lock:seat0,container:vm:dev,unknown blocker",
             "system job update, screen handover (screen), lock screen (seat0), container vm:dev, unknown blocker"),
            ("handover:,lock:,program:,container:,ssh:,compute:",
             "a screen handover, the lock screen, a program, a container, an SSH session, a compute environment"),
        ] {
            var changed = fields
            changed["blockers"] = raw
            check(UpdateHostState.formatBlockers(raw) == formatted, "formats blockers \(raw.debugDescription)")
            check(decode(changed)?.formattedBlockers == formatted, "formats decoded blockers \(raw.debugDescription)")
        }
        for (phase, canStart) in [("idle", true), ("checking", false), ("queued", false), ("downloading", false),
                                  ("building", false), ("applying", false), ("trust_needed", false), ("choices_needed", false),
                                  ("applied_live", true), ("reconnect_to_apply", false), ("restart_needed", true), ("failed", true)] {
            var changed = fields
            changed["phase"] = phase
            check(decode(changed)?.canStartUpdate == canStart, "parses phase \(phase) with the correct update readiness")
        }
        for (key, value) in [("type", "status"), ("phase", "unknown"), ("locked", 1), ("pendingCount", true),
                             ("pendingCount", -1), ("canCancel", NSNull()), ("summary", 3),
                             ("trustKeys", [["package": "pkg"]]),
                             ("choices", [["capability": "virtual", "spec": "virtual", "options": [7], "command": provider]])] as [(String, Any)] {
            var changed = fields
            changed[key] = value
            check(decode(changed) == nil, "rejects invalid update state field \(key)")
        }
        for key in fields.keys.sorted() {
            var changed = fields
            changed[key] = nil
            check(decode(changed) == nil, "requires update state field \(key)")
        }
    }

    static func updateOutputTests() {
        func frame(_ fields: [String: Any]) -> UpdateLogFrame? { try? UpdateLogFrame.parse(Wire.json(fields)) }
        let first = frame(["type": "log", "job": 0, "start": true, "text": ""])
        check(first?.job == 0 && first?.start == true && first?.text == "", "accepts the empty initial log")
        let raw = "\u{1b}[31m检测\rChecking\r\nPartial line"
        let fields: [String: Any] = ["type": "log", "job": 2, "start": false, "text": raw]
        let next = frame(fields)
        check(next?.job == 2 && next?.start == false && next?.text == raw, "decodes raw UTF-8 log text from the next job")
        for (key, value) in [("job", -1), ("job", true), ("start", 1), ("text", 2), ("type", "state"), ("text", NSNull())] as [(String, Any)] {
            var invalid = fields
            invalid[key] = value
            check(frame(invalid) == nil, "rejects invalid log frame field \(key)")
        }

        var output = UpdateOutputText()
        let text = NSMutableString(string: "")
        func append(_ chunk: String) -> String {
            let edit = output.consume(chunk)
            text.replaceCharacters(in: NSRange(location: text.length - edit.removeTail, length: edit.removeTail), with: edit.append)
            if output.needsTrim {
                let drop = output.discardPrefix(in: text)
                text.deleteCharacters(in: NSRange(location: 0, length: drop))
            }
            return text as String
        }
        check(append("Installing 🖥\r") == "Installing 🖥" && append("Done\rShort") == "Short",
              "redraw replaces the current line, including earlier chunks and multibyte characters")
        check(append("\r") == "Short" && append("\nnext\r\n") == "Short\nnext\n",
              "CRLF is a newline whether or not split between chunks")
        check(append("\u{1b}[3") == "Short\nnext\n" && append("1mred\u{1b}[0m") == "Short\nnext\nred",
              "drops a CSI escape sequence split between chunks")
        check(append("\u{1b}]8;;https://example.invalid\u{1b}") == "Short\nnext\nred" && append("\\ link\u{1b}]8;;\u{7}") == "Short\nnext\nred link",
              "drops an OSC string and its split terminator")
        output = UpdateOutputText(limit: 8)
        text.setString("")
        check(append("甲\nbb\ncc") == "bb\ncc" && append("c\ndd") == "ccc\ndd",
              "enforces the UTF-8 limit by trimming whole lines from the start")
        check(append("123456789") == "" && append("suffix") == "" && append("\nnew") == "new",
              "drops an entire oversized line even when split across chunks")
    }

    static func main() {
        updateStateTests()
        updateOutputTests()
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
        let plain = DiscoveryProfile.parseTXT(txt(required))
        for link in [LinkKind.cable, .lan] {
            let displayAndUpdate = DiscoveryProfile.parseTXT(txt(required + ["o=du"]), link: link)
            let onlyUpdate = DiscoveryProfile.parseTXT(txt(required + ["o=u"]), link: link)
            let combined = DiscoveryProfile.parseTXT(txt(required + ["o=dsu"]), link: link)
            check(displayAndUpdate?.updates == true && displayAndUpdate?.displays == true && displayAndUpdate?.sends == false
                  && onlyUpdate?.updates == true && onlyUpdate?.displays == false && onlyUpdate?.sends == false
                  && combined?.updates == true && combined?.displays == true && combined?.sends == true && plain?.updates == false,
                  "reads o=du, o=u and o=dsu cleanly on \(link.label)")
        }
        for field in ["hostid=0123456789abcdef", "paired=1", "extended=1", "t3=\(tagHex)", "extra=1", "flag"] {
            check(plain != nil && DiscoveryProfile.parseTXT(txt(required + [field])) == plain
                  && DiscoveryProfile.parseTXT(txt(required + [field]), link: .lan) == plain,
                  "ignores the unknown TXT field \(field) (RFC 6763 6.3)")
        }
        for (field, displays, sends, now) in [(nil, true, false, false), ("o=ds", true, true, false), ("O=ds", true, true, false),
                                              ("o=sn", false, true, true), ("o=ns", false, true, true), ("o=xsyn", false, true, true),
                                              ("o=s", false, true, false), ("o=d", true, false, false), ("o=dsx", true, true, false),
                                              ("o=", false, false, false)] as [(String?, Bool, Bool, Bool)] {
            for link in [LinkKind.cable, .lan] {
                let parsed = DiscoveryProfile.parseTXT(txt(required + [field].compactMap { $0 }), link: link)
                check(parsed?.displays == displays && parsed?.sends == sends && parsed?.asksNow == now,
                      "\(field ?? "no o field") on \(link.label): \(displays ? "" : "not ")a display, \(sends ? "sends" : "does not send") its screen\(now ? ", now" : "")")
            }
        }
        check(DiscoveryProfile.parseTXT(txt(required + ["o=s", "O=ds"])) == nil && DiscoveryProfile.parseTXT(txt(required + ["o"])) == nil,
              "rejects a duplicate o field and one without a value")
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
        let lanLink = ReceiverLink(name: "wired", index: 8, kind: .lan)
        let wifiLink = ReceiverLink(name: "wifi", index: 7, kind: .lan, wireless: true)
        let hostID = "host-aaaaaaaa"
        let peer = StoredPeer(hostID: hostID, displayName: "Receiver", identity: "locachy-peer-legacy",
                              pskBase32: "77777777777777777777777774", createdAt: "", lastUsedAt: "")
        let wrongPeer = StoredPeer(hostID: hostID, displayName: "Receiver", identity: peer.identity,
                                   pskBase32: "AAAAAAAAAAAAAAAAAAAAAAAAAA", createdAt: "", lastUsedAt: "")
        if let adv = DiscoveryProfile.parseTXT(txt(required + ["t0=\(tagHex)", codeField, "o=dsu"])) {
            let opening = ResolvedReceiver(name: "LOCachy-00112233445566ff", link: link, address: "fe80::1", advertisement: adv)
            let same = ResolvedReceiver(name: opening.name, link: lanLink, address: "fe80::2", advertisement: adv)
            let next = ResolvedReceiver(name: "LOCachy-8899aabbccddeeff", link: link, address: opening.address, advertisement: adv)
            let roles = SessionRole.allCases.compactMap { opening.choice(matching: [peer], role: $0) }
            if let update = roles.first(where: { $0.role == .update }),
               let alternate = same.choice(matching: [peer], role: .update), let reopened = next.choice(matching: [peer], role: .update) {
                check(update.sessionKey == "update:paired:\(hostID)" && update.credential == .paired(peer)
                      && ReceiverRouting.preferred(roles + [alternate]) == roles,
                      "routes one paired update session alongside display and view, preferring the cable")
                check(opening.choice(matching: [], role: .update) == nil
                      && opening.choice(matching: [wrongPeer], role: .update, remembered: [ReceiverChoice.instanceKey(opening.name): hostID]) == nil,
                      "update discovery never uses the cable code or an unmatched stored credential")
                var policy = DialPolicy()
                let backoff = ReconnectBackoff()
                func dial(_ offer: ReceiverChoice) -> DialPolicy.Decision {
                    policy.decide(offer, switchedOn: false, refused: false, backoff: backoff, now: 0)
                }
                check(dial(update) == .now, "dials update control regardless of the view switch")
                policy.passOver(update.sessionKey, offers: [update, alternate])
                check(policy.update([]).isEmpty && policy.update([update, alternate]).isEmpty
                      && dial(update) == .no && dial(alternate) == .no,
                      "does not retry a refused opening across paths or discovery withdrawal")
                check(policy.update([reopened]) == [update.sessionKey] && dial(reopened) == .now,
                      "a new opening can authorize update control again")
                let redial = ReloadRedial(previousPublications: [adv.nonce], noticedAt: 10)
                let fresh = Data(repeating: 0, count: adv.nonce.count)
                check(redial.decide(publication: adv.nonce, now: 100) == .no && redial.decide(publication: nil, now: 100) == .no,
                      "a reload waits for a new publication, not a deadline or stale endpoint")
                if case .after(let delay) = redial.decide(publication: fresh, now: 10.1) {
                    check(abs(delay - 0.2) < 0.001 && redial.decide(publication: fresh, now: 10.4) == .now,
                          "a new publication redials with only the remaining reload grace period")
                } else { check(false, "a fresh publication uses the reload grace period") }
            } else { check(false, "resolve update control on both paths and on a new opening") }
        } else { check(false, "parse paired update advertisement") }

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
            // The other direction: offered by o, and only to a stored credential.
            var sending = both
            sending.sends = true
            var onlySending = sending
            onlySending.displays = false
            func offer(_ advertisement: DiscoveryAdvertisement, _ peers: [StoredPeer], _ role: SessionRole) -> ReceiverChoice? {
                ResolvedReceiver(name: hostID, link: link, address: "fe80::1", advertisement: advertisement)
                    .choice(matching: peers, role: role)
            }
            check(offer(both, [peer], .view) == nil && offer(sending, [peer], .view)?.credential == .paired(peer)
                  && offer(sending, [peer], .display) == paired,
                  "offers the screen of a receiver that sends beside its display")
            check(offer(sending, [wrongPeer], .view) == nil && offer(onlySending, [], .view) == nil,
                  "never offers a receiver's screen for the cable's session code")
            check(offer(onlySending, [peer], .display) == nil && offer(onlySending, [], .display) == nil
                  && offer(onlySending, [peer], .view) != nil,
                  "never dials a receiver that only sends for display, neither paired nor with the session code")
            if let view = offer(sending, [peer], .view), let display = offer(sending, [peer], .display) {
                check(view.peerKey == display.peerKey && view.endpointKey == display.endpointKey
                      && view.sessionKey == ReceiverChoice.viewKey(display.sessionKey) && display.sessionKey == display.peerKey
                      && view.id != display.id && view != display,
                      "keeps the two directions of one receiver apart as sessions on one path")
                check(ReceiverRouting.preferred([view, display]) == [view, display]
                      && !ReceiverRouting.canDial(view, beside: display) && ReceiverRouting.canDial(view, beside: nil),
                      "routes each direction by itself")
            } else { check(false, "resolve both directions of one receiver") }
            // Send mode on the cable: a view for a paired Mac, else a connection for pairing alone.
            var sendMode = onlySending
            sendMode.asksNow = true
            let unpaired = SessionRole.allCases.compactMap { offer(sendMode, [wrongPeer], $0) }
            check(unpaired.map(\.role) == [.pairing] && unpaired.first?.credential == .session(sampleCode)
                  && SessionRole.allCases.compactMap { offer(sendMode, [peer], $0) }.map(\.role) == [.view]
                  && SessionRole.allCases.compactMap { offer(both, [], $0) }.map(\.role) == [.display],
                  "a computer in send mode is dialed with the cable's code only to pair, once paired only for its screen, never for a display")
            let cable = ResolvedReceiver(name: "send-instance", link: link, address: "fe80::1", advertisement: sendMode)
            let known = [ReceiverChoice.instanceKey("send-instance"): hostID]
            let other = StoredPeer(hostID: hostID, displayName: "Receiver", identity: peer.identity,
                                   pskBase32: wrongPeer.pskBase32, createdAt: "", lastUsedAt: "")
            check(cable.choice(matching: [other], role: .view, remembered: known)?.credential == .paired(other)
                  && cable.choice(matching: [other], role: .pairing, remembered: known) == nil
                  && cable.choice(matching: [], role: .pairing, remembered: known)?.credential == .session(sampleCode),
                  "once remembered over the cable it is dialed as paired although its offer does not know the pairing yet")
            // Paired by code over the network while the cable's session code waits.
            if let waiting = offer(sendMode, [], .pairing), let view = offer(sendMode, [peer], .view),
               let active = offer(both, [], .display), let display = offer(both, [peer], .display) {
                let elsewhere = ResolvedReceiver(name: hostID, link: lanLink, address: "fe80::1", advertisement: sendMode)
                    .choice(matching: [peer], role: .view)
                check(ReceiverRouting.isPairedNow(waiting, [view]) && ReceiverRouting.isPairedNow(active, [display]),
                      "sees that a computer known by its session code has been paired")
                check(!ReceiverRouting.isPairedNow(waiting, [waiting]) && !ReceiverRouting.isPairedNow(waiting, [elsewhere].compactMap { $0 })
                      && !ReceiverRouting.isPairedNow(view, [view]),
                      "takes neither the same unpaired offer, nor one on another link, nor a paired connection for that")
            } else { check(false, "resolve session-code and paired offers of one computer") }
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
                    check(cableOffer.rank == .cable && lanOffer.rank == .wiredLAN && wirelessOffer.rank == .halfWirelessLAN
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
                    // This Mac on both Ethernet and Wi-Fi, the receiver on either: fewer wireless ends first.
                    if let macWireless = ResolvedReceiver(name: lanOffer.name, link: wifiLink, address: lanOffer.address,
                                                          advertisement: lanAdvertisement).choice(matching: [peer]),
                       let bothWireless = ResolvedReceiver(name: wirelessOffer.name, link: wifiLink, address: wirelessOffer.address,
                                                           advertisement: wirelessAdvertisement).choice(matching: [peer]) {
                        check(macWireless.rank == .halfWirelessLAN && bothWireless.rank == .wirelessLAN
                              && ReceiverRouting.preferred([macWireless, lanOffer]) == [lanOffer]
                              && ReceiverRouting.preferred([bothWireless, wirelessOffer]) == [wirelessOffer]
                              && ReceiverRouting.preferred([bothWireless, macWireless]) == [macWireless],
                              "reaches a receiver over this Mac's Ethernet before its Wi-Fi, whichever was discovered first")
                        check(ReceiverRouting.canDial(lanOffer, beside: macWireless) && ReceiverRouting.canDial(wirelessOffer, beside: bothWireless)
                              && !ReceiverRouting.canDial(macWireless, beside: lanOffer) && !ReceiverRouting.canDial(bothWireless, beside: wirelessOffer)
                              && !ReceiverRouting.canDial(macWireless, beside: wirelessOffer) && !ReceiverRouting.canDial(wirelessOffer, beside: macWireless),
                              "moves from this Mac's Wi-Fi to its Ethernet, never back and never between equal paths")
                        check(macWireless.opening == lanOffer.opening && bothWireless.opening == wirelessOffer.opening,
                              "this Mac's interface does not change which opening of the receiver an offer belongs to")
                    } else { check(false, "resolve the offers on this Mac's Wi-Fi") }
                    // An endpoint whose path did not answer is skipped while its receiver has another.
                    let cableDead = { (offer: ReceiverChoice) in offer.endpointKey == cableOffer.endpointKey }
                    check(ReceiverRouting.preferred([cableOffer, lanOffer, wirelessOffer], skipping: cableDead) == [lanOffer]
                          && ReceiverRouting.preferred([wirelessOffer, cableOffer], skipping: cableDead) == [wirelessOffer]
                          && ReceiverRouting.preferred([cableOffer, wirelessOffer, lanOffer],
                                                       skipping: { $0 != wirelessOffer }) == [wirelessOffer],
                          "dials the next-ranked endpoint of a receiver whose better path did not answer")
                    check(ReceiverRouting.preferred([wirelessOffer, lanOffer, cableOffer], skipping: { _ in true }) == [cableOffer]
                          && ReceiverRouting.preferred([wirelessOffer, lanOffer], skipping: { _ in true }) == [lanOffer]
                          && ReceiverRouting.preferred([cableOffer], skipping: cableDead) == [cableOffer],
                          "keeps the best-ranked endpoint when every endpoint of the receiver did not answer")
                    check(ReceiverRouting.preferred([otherWireless, cableOffer, lanOffer], skipping: cableDead) == [lanOffer, otherWireless]
                          && ReceiverRouting.preferred([otherWireless, lanOffer],
                                                       skipping: { $0.endpointKey == otherWireless.endpointKey }) == [lanOffer, otherWireless],
                          "an unanswered path neither hides another receiver nor leaves its own receiver with nothing to dial")
                    // A view has the same path preference and falls back the same way.
                    let views = [wirelessOffer, lanOffer, cableOffer].map { offer -> ReceiverChoice in
                        var view = offer
                        view.role = .view
                        return view
                    }
                    check(ReceiverRouting.preferred(views + [cableOffer]) == [views[2], cableOffer]
                          && ReceiverRouting.preferred(views, skipping: cableDead) == [views[1]]
                          && ReceiverRouting.canDial(views[2], beside: views[0]) && !ReceiverRouting.canDial(views[0], beside: views[1]),
                          "prefers cable, wired and wireless for a view as for a display")
                    // The cable is advertised but dead, and the network carries both directions.
                    var paths = UnreachableEndpoints()
                    let lapse = UnreachableEndpoints.lifetime
                    let advertised = Set(views.map(\.endpointKey))
                    func moves(_ from: ReceiverChoice, _ to: ReceiverChoice, _ now: TimeInterval) -> Bool {
                        ReceiverRouting.shouldMove(from, to: to, unreachable: paths, now: now)
                    }
                    check(moves(views[1], views[2], 0) && moves(lanOffer, cableOffer, 0) && !moves(views[2], views[1], 0),
                          "moves either direction to a better endpoint that has not failed, never to a worse one")
                    paths.mark(cableOffer.endpointKey, now: 0)
                    check(!moves(views[1], views[2], 1) && !moves(lanOffer, cableOffer, 1),
                          "moves nothing to an endpoint that has just not answered")
                    let lapsed = paths.prune(advertised: advertised, now: lapse)
                    check(lapsed && moves(lanOffer, cableOffer, lapse) && !moves(views[1], views[2], lapse)
                          && !moves(views[1], views[2], 100 * lapse),
                          "a lapsed mark lets a display try the better endpoint again, but does not interrupt a running view")
                    check(ReceiverRouting.preferred(views, skipping: { paths.contains($0.endpointKey, now: lapse) }) == [views[2]],
                          "a view without a connection may try that endpoint again after the mark has lapsed")
                    _ = paths.prune(advertised: advertised.subtracting([cableOffer.endpointKey]), now: lapse)
                    check(moves(views[1], views[2], lapse), "moves a view once the failed endpoint was withdrawn and advertised anew")
                    paths.mark(cableOffer.endpointKey, now: lapse)
                    paths.removeAll()
                    check(moves(views[1], views[2], lapse), "moves a view once the links have changed")
                    // The switch "Show NAME's screen" against what happens to its view.
                    var policy = DialPolicy()
                    var backoff = ReconnectBackoff()
                    let view = views[1]
                    var second = ResolvedReceiver(name: "restarted-instance", link: lanLink, address: "fe80::2",
                                                  advertisement: lanAdvertisement).choice(matching: [peer])
                    second?.role = .view
                    func dial(_ offer: ReceiverChoice?, on: Bool = true, refused: Bool = false, now: TimeInterval) -> DialPolicy.Decision {
                        policy.decide(offer, switchedOn: on, refused: refused, backoff: backoff, now: now)
                    }
                    check(dial(view, on: false, now: 0) == .no && dial(lanOffer, on: false, now: 0) == .now,
                          "with the switch off a screen is never dialed, and the extended display connects as before")
                    check(dial(nil, now: 0) == .no && dial(view, now: 0) == .now,
                          "with the switch on a screen is dialed as soon as it is offered, also at the app's start")
                    check(dial(view, refused: true, now: 0) == .no, "a refused credential is not dialed again")
                    // closing, refused off, refused busy, unavailable, a broken link and
                    // closing a window that only waited are one case: the switch stays.
                    let delay = backoff.recordFailure(for: view.sessionKey, now: 10)
                    check(dial(view, now: 10) == .after(delay) && dial(view, now: 10 + delay) == .now && dial(lanOffer, now: 10) == .now,
                          "a view that ended with its switch on is dialed again with the usual backoff, apart from its display")
                    check(dial(nil, now: 10 + delay) == .no, "a view whose offer was withdrawn waits for the next one")
                    backoff.reset(for: view.sessionKey)
                    check(dial(second, now: 10) == .now, "dials the offer that follows at once")
                    check(dial(view, on: false, now: 20) == .no && dial(view, now: 20) == .now,
                          "a view closed while it showed the picture, which is the switch, stays closed until it is switched on")
                    // Send mode: dialed only for a click, whatever the switch says.
                    func sendMode(_ name: String, wireless: Bool = false) -> ReceiverChoice {
                        ReceiverChoice(name: name, link: lanLink, address: "fe80::2", port: DiscoveryProfile.port, credential: .paired(peer),
                                       wireless: wireless, role: .view, asksNow: true)
                    }
                    let opening = sendMode("LOCachy-00112233445566ff"), wireless = sendMode("LOCachy-ffeeddccbbaa9900", wireless: true)
                    let next = sendMode("LOCachy-8899aabbccddeeff")
                    check(opening.opening == wireless.opening && opening.opening != next.opening && opening.opening == opening.name,
                          "the wired and the wireless offer of one opening of the mode are one opening")
                    check(dial(opening, on: false, now: 40) == .no && dial(opening, now: 40) == .no,
                          "a computer that enters send mode opens nothing here, with the switch off and on")
                    policy.ask(opening.sessionKey, offers: [opening])
                    check(dial(opening, on: false, now: 40) == .now && dial(wireless, on: false, now: 40) == .now
                          && dial(opening, on: false, refused: true, now: 40) == .no,
                          "a click opens it, on every link of this opening")
                    policy.passOver(opening.sessionKey, offers: [opening])
                    check(policy.update([opening, wireless]).isEmpty && policy.update([]).isEmpty && policy.update([wireless]).isEmpty
                          && dial(opening, on: false, now: 40) == .no && dial(wireless, on: false, now: 40) == .no,
                          "a closed picture stays closed for this opening of the mode, on every link and when its offer comes back")
                    check(policy.update([next]) == [next.sessionKey] && dial(next, on: false, now: 40) == .no && dial(next, now: 40) == .no,
                          "the next opening of the mode waits for a click again")
                    policy.ask(next.sessionKey, offers: [next])
                    policy.passOver(next.sessionKey, offers: [next])
                    check(dial(next, now: 40) == .no && policy.asks(next), "a stream that cannot be shown is not dialed again, its window stays")
                    policy.ask(next.sessionKey, offers: [next])
                    check(dial(next, now: 40) == .now, "a click opens it in the same opening too")
                    // Leaving the mode against losing the link: 8 is the network here, 4 the cable.
                    var modes = SendModes()
                    var overCable = ReceiverChoice(name: opening.name, link: link, address: "fe80::1", port: DiscoveryProfile.port,
                                                   credential: .paired(peer), role: .view, asksNow: true)
                    let key = overCable.sessionKey
                    check(!modes.asks(key) && !modes.update([overCable]) && modes.asks(key), "an offer with n is send mode")
                    check(modes.update([]) && modes.asks(key), "an offer that went away is undecided until the links were checked")
                    modes.checked(linksUp: [8])
                    check(modes.asks(key) && !modes.update([]), "without its cable the view goes on waiting")
                    modes.checked(linksUp: [4, 8])
                    check(modes.asks(key), "the cable alone coming back does not end that")
                    _ = modes.update([overCable])
                    _ = modes.update([])
                    modes.checked(linksUp: [4, 8])
                    check(!modes.asks(key), "an offer withdrawn while its link stays up means that the mode was left")
                    _ = modes.update([overCable, opening])
                    check(!modes.update([opening]) && modes.asks(key), "the offer on another link keeps asking when the cable is pulled")
                    _ = modes.update([])
                    modes.checked(linksUp: [4])
                    check(modes.asks(key), "only the links of the last offers count")
                    overCable.asksNow = false
                    check(!modes.update([overCable]) && !modes.asks(key), "an offer without n means that the mode was left")
                    // A stream this Mac cannot show.
                    policy.passOver(view.sessionKey, offers: [view, views[0]])
                    check(policy.update([view, views[0]]).isEmpty && policy.update([view]).isEmpty && dial(view, now: 30) == .no
                          && dial(lanOffer, now: 30) == .now,
                          "an offer whose stream this Mac cannot show is not dialed again, its display is")
                    if let second {
                        check(policy.update([view, second]) == [view.sessionKey] && dial(view, now: 30) == .now,
                              "the next offer is dialed, also before the old one has gone")
                    } else { check(false, "resolve a receiver's next offer") }
                    policy.passOver(view.sessionKey, offers: [view])
                    policy.allow(view.sessionKey)
                    check(dial(view, now: 30) == .now, "the person can have it dialed at any time")
                    let otherLAN = ReceiverLink(name: "wired2", index: 9, kind: .lan)
                    let sameAddress = ResolvedReceiver(name: "network-instance", link: otherLAN, address: "fe80::2",
                                                       advertisement: lanAdvertisement).choice(matching: [peer])
                    check(Set([cableOffer, lanOffer, wirelessOffer].map(\.endpointKey)).count == 3
                          && sameAddress?.peerKey == lanOffer.peerKey && sameAddress?.endpointKey != lanOffer.endpointKey,
                          "names an unanswered path by link and address, apart from the receiver's other endpoints")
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
                check(wirelessOffer.key == wiredOffer.key && wiredOffer.rank == .wiredLAN && wirelessOffer.rank == .halfWirelessLAN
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

        // The TLS identity asks for the direction; nonce and HMAC are the same.
        do {
            let psk = Data(repeating: 0xff, count: 16)
            for (role, prefix) in [(SessionRole.display, "p"), (.view, "v"), (.update, "u")] {
                let identity = try PSKDerivation.pairedIdentity(psk: psk, role: role)
                let digits = String(identity.dropFirst())
                let nonce = Wire.decodeHex(String(digits.prefix(32)))
                let mac = nonce.map {
                    HMAC<SHA256>.authenticationCode(for: Data("locachy-extdisplay-identity".utf8) + $0, using: SymmetricKey(data: psk))
                }
                check(identity.hasPrefix(prefix) && identity.utf8.count == 65
                      && mac.map { Wire.hex(Data($0.prefix(16))) } == String(digits.dropFirst(32)),
                      "a paired \(role) connection identifies itself as \(prefix) + nonce + HMAC")
            }
        } catch { check(false, "paired identity: \(error)") }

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

        // End reasons as SecureTransport words them.
        let pathFailures = [
            "Receiver connection failed: \(NWError.posix(.ETIMEDOUT)). Check the cable and receiver credential and Local Network permission",
            "Receiver connection failed: \(NWError.posix(.ECONNREFUSED)). Check the selected interface and stored receiver credential and Local Network permission",
            "Receiver connection failed: \(NWError.posix(.EHOSTUNREACH)). Check the cable and receiver credential and Local Network permission",
            "Receiver handshake timed out (10.0s)",
            "Display session timed out (no peer data for 6.0s)",
            "Display link lost (cable path unviable)",
            "Display disconnected (cable: \(NWError.posix(.ECONNRESET)))",
            "Screen view session timed out (no peer data for 6.0s)",
            "Screen view link lost (network path unviable)",
        ]
        let otherEnds = [
            "Display disconnected (cable: peer closed)",
            "Receiver did not send hello or held within 6 seconds",
            "Timed out waiting for the receiver to close after release",
            "Receiver ended the session",
            "Receiver advertisement updated",
            "Stopped by the Mac",
            "Receiver did not answer the request to see its screen within 6 seconds",
        ] + ViewRefusal.allCases.map(\.endReason)
        check(pathFailures.allSatisfy(ReceiverRouting.isPathFailure)
              && !otherEnds.contains(where: ReceiverRouting.isPathFailure),
              "falls back only on transport-level ends: timeouts, unviable paths and POSIX errors such as refused or unreachable")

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

        var marks = UnreachableEndpoints()
        let lifetime = ReconnectBackoff.maxDelay
        marks.mark("4/fe80::1", now: 100)
        check(marks.contains("4/fe80::1", now: 100) && !marks.contains("8/fe80::1", now: 100)
              && !marks.contains("4/fe80::2", now: 100),
              "marks one endpoint by link and address, not every path to the receiver")
        check(UnreachableEndpoints.lifetime == lifetime
              && marks.contains("4/fe80::1", now: 100 + lifetime - 0.5) && !marks.contains("4/fe80::1", now: 100 + lifetime)
              && marks.nextExpiry == 100 + lifetime,
              "an unreachable mark lapses after the longest reconnect backoff")
        check(!marks.prune(advertised: ["4/fe80::1", "8/fe80::2"], now: 110) && marks.contains("4/fe80::1", now: 110),
              "keeps a mark while its endpoint stays advertised")
        check(marks.prune(advertised: ["8/fe80::2"], now: 111) && !marks.contains("4/fe80::1", now: 111) && marks.nextExpiry == nil,
              "clears a mark when its advertisement goes away, so the endpoint is dialed again when it returns")
        marks.mark("4/fe80::1", now: 200)
        check(marks.prune(advertised: ["4/fe80::1"], now: 200 + lifetime) && marks.nextExpiry == nil,
              "drops a lapsed mark so the better-endpoint move applies again")
        marks.mark("4/fe80::1", now: 300)
        marks.mark("8/fe80::2", now: 305)
        let earliest = marks.nextExpiry
        marks.removeAll()
        check(earliest == 300 + lifetime && !marks.contains("4/fe80::1", now: 306)
              && !marks.contains("8/fe80::2", now: 306) && marks.nextExpiry == nil,
              "clears every mark when the Thunderbolt or LAN topology changes")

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
            // Written by 0.8.x: no showsScreen in the file.
            let oldFile = try String(contentsOf: storeFile, encoding: .utf8)
            check(!oldFile.contains("showsScreen") && found?.showsScreen == nil, "loads an older file with the screen switched off")
            func switchedOn() -> Bool? { PeerStore(fileURL: storeFile).lookup(hostID: "x1yoga-01234567")?.showsScreen }
            try reloaded.set(\.showsScreen, true, hostID: "x1yoga-01234567")
            check(switchedOn() == true, "remembers a receiver's screen switched on")
            reloaded.touchLastUsed(hostID: "x1yoga-01234567", displayName: "Renamed")
            try reloaded.save(parsed)
            check(switchedOn() == true, "keeps the switch when the receiver is used and when it is paired again")
            try reloaded.set(\.showsScreen, false, hostID: "x1yoga-01234567")
            try reloaded.set(\.showsScreen, true, hostID: "x1yoga-99999999")
            check(switchedOn() == false && reloaded.all().count == 1, "remembers it switched off, and stores nothing for an unknown receiver")
            func soundOn() -> Bool? { PeerStore(fileURL: storeFile).lookup(hostID: "x1yoga-01234567")?.playsSound }
            check(soundOn() == nil, "its sound is on until it is switched off")
            try reloaded.set(\.playsSound, false, hostID: "x1yoga-01234567")
            try reloaded.save(parsed)
            check(soundOn() == false && switchedOn() == false, "remembers the sound switched off, apart from the screen's switch")
            try reloaded.set(\.showsScreen, true, hostID: "x1yoga-01234567")
            let removed = try reloaded.remove(hostID: "x1yoga-01234567")
            check(removed && reloaded.lookup(hostID: "x1yoga-01234567") == nil,
                  "PeerStore removes stored peers cleanly")
            try reloaded.save(parsed)
            check(switchedOn() == nil, "forgetting a receiver forgets its switch")
            try reloaded.remove(hostID: "x1yoga-01234567")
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
