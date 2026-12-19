// SPDX-License-Identifier: GPL-3.0-or-later
// Loopback interoperability client for the cable profile. It uses production
// tlsOptions(), profileOK(), and PSK derivation; the code arrives on stdin.
// Loopback is used only here: production never dials 127.0.0.1.
import Foundation
import Network

@main
enum TLSLoopback {
    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 4, let port = NWEndpoint.Port(arguments[1]),
              ["paired", "session", "bad-mac"].contains(arguments[2]),
              ["ready", "reject-tls", "reject-profile", "refuse"].contains(arguments[3]) else {
            fputs("usage: tls-loopback PORT paired|session|bad-mac ready|reject-tls|reject-profile|refuse < code-pipe\n", stderr)
            exit(2)
        }
        do {
            try run(port: port, mode: arguments[2], expected: arguments[3])
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }

    private static func run(port: NWEndpoint.Port, mode: String, expected: String) throws {
        var key = try PairingCode.read()
        defer { key.resetBytes(in: 0..<key.count) }
        let identity: String
        if mode == "session" {
            identity = Wire.identity
        } else {
            let derived = try PSKDerivation.pairedIdentity(psk: key)
            let another = try PSKDerivation.pairedIdentity(psk: key)
            guard derived.prefix(33) != another.prefix(33) else { throw SenderError("Paired identity nonce was reused") }
            // Preserve the generated nonce and change only one digit in the HMAC.
            identity = mode == "bad-mac" ? String(derived.dropLast()) + (derived.last == "0" ? "1" : "0") : derived
        }
        let queue = DispatchQueue(label: "locachy.tls-loopback")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let tls = SecureTransport.tlsOptions(key: key, identity: identity, queue: queue)
        key.resetBytes(in: 0..<key.count)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: tls, tcp: tcp))
        let frame = try Wire.frame(Wire.json(["type": "ping"]))
        let finished = DispatchSemaphore(value: 0)
        var outcome: (kind: String, detail: String)?
        var profileAccepted = false
        func complete(_ kind: String, _ detail: String) {
            guard outcome == nil else { return }
            outcome = (kind, detail)
            connection.stateUpdateHandler = nil
            connection.cancel()
            finished.signal()
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard SecureTransport.profileOK(connection) else {
                    complete("reject-profile", "profile check after handshake, before sending")
                    return
                }
                profileAccepted = true
                connection.send(content: frame, completion: .contentProcessed { error in
                    if let error {
                        complete("send-failed", "\(error)")
                    } else {
                        // The independent listener acknowledges only after reading
                        // the frame, so success does not depend on a cancellation delay.
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                            if data == Data([0x06]) {
                                complete("ready", "TLS v2 and acknowledged application frame (\(mode))")
                            } else {
                                complete("send-failed", "Listener did not acknowledge the frame (\(String(describing: error)))")
                            }
                        }
                    }
                })
            case .failed(let error), .waiting(let error):
                // Refused or reset TCP alone says nothing about the TLS profile.
                let kind: String
                if profileAccepted { kind = "send-failed" }
                else if case .tls = error { kind = "reject-tls" }
                else { kind = "transport" }
                complete(kind, "\(error)")
            default:
                break
            }
        }
        connection.start(queue: queue)
        guard finished.wait(timeout: .now() + 8) == .success, let outcome else {
            connection.cancel()
            throw SenderError("Timed out waiting for the TLS loopback result")
        }
        if outcome.kind == expected || (expected == "refuse" && ["reject-profile", "reject-tls"].contains(outcome.kind)) {
            print("PASS: \(outcome.kind) — \(outcome.detail)")
        } else {
            throw SenderError("Expected \(expected), got \(outcome.kind): \(outcome.detail)")
        }
    }
}
