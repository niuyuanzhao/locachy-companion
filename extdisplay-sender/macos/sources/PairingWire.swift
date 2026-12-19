// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

// Why a pairing by code did not finish, worded for the person at the Mac.
enum PairingFailure: Error, Equatable, CustomStringConvertible {
    case wrongCode
    case refused(receiver: String)
    case windowClosed
    case busy
    case failed(String)

    var description: String {
        switch self {
        case .wrongCode: return "The code did not match"
        case .refused(let receiver): return "\(receiver) refused the pairing"
        case .windowClosed: return "The pairing window on the receiver closed"
        case .busy: return "Another host is pairing; try again"
        case .failed(let detail): return detail
        }
    }
}

// First pairing by an 8-digit code (SPAKE2+, RFC 9383) on a receiver's LAN
// listener: u32 big-endian length + compact JSON frames of at most 1024 bytes,
// lowercase hex, then one sealed box each way.
//   S->R {"type":"pair","n":N,"share":shareP}
//   R->S {"type":"pair-verify","share":shareV,"confirm":confirmV} | {"type":"pair-refused","reason":R}
//   S->R {"type":"pair-confirm","confirm":confirmP,"box":seal_c2s({"name":NAME})}
//   R->S {"type":"pair-done","box":seal_s2c({"result":"paired",...} | {"result":"declined"})}
enum PairingWire {
    static let suite = "P256-SHA256"
    static let label = "locachy-extdisplay-pair-v1"
    static let maxFrame = 1024

    enum Reply: Equatable {
        case verify(share: Data, confirm: Data)
        case refused(PairingFailure)
    }

    enum Outcome: Equatable {
        case paired(PairingResult)
        case declined
    }

    // SPAKE2+ salt is the advertisement nonce; the context is the label followed by it.
    static func context(nonce: Data) -> Data { Data(label.utf8) + nonce }

    static func pairFrame(nonce: Data, share: Data) throws -> Data {
        try frame(Wire.compactJSON(["type": "pair", "n": Wire.hex(nonce), "share": Wire.hex(share)]))
    }

    static func confirmFrame(confirm: Data, name: String, key: SymmetricKey) throws -> Data {
        let box = try seal(Wire.compactJSON(["name": name]), key: key, type: "pair-confirm")
        return try frame(Wire.compactJSON(["type": "pair-confirm", "confirm": Wire.hex(confirm), "box": box]))
    }

    static func reply(_ payload: Data, shareSize: Int, confirmSize: Int) throws -> Reply {
        let object = try Wire.object(payload)
        switch object["type"] as? String {
        case "pair-verify":
            guard object.count == 3, let share = hexField(object["share"], bytes: shareSize),
                  let confirm = hexField(object["confirm"], bytes: confirmSize) else {
                throw PairingFailure.failed("The receiver sent an invalid pair-verify frame")
            }
            return .verify(share: share, confirm: confirm)
        case "pair-refused":
            guard object.count == 2, let reason = object["reason"] as? String else {
                throw PairingFailure.failed("The receiver sent an invalid pair-refused frame")
            }
            switch reason {
            case "closed", "stale": return .refused(.windowClosed)
            case "busy": return .refused(.busy)
            default: throw PairingFailure.failed("The receiver refused pairing for an unknown reason: \(reason)")
            }
        default:
            throw PairingFailure.failed("The receiver sent an unexpected frame instead of pair-verify")
        }
    }

    static func outcome(_ payload: Data, key: SymmetricKey) throws -> Outcome {
        let object = try Wire.object(payload)
        guard object["type"] as? String == "pair-done", object.count == 2, let box = object["box"] as? String else {
            throw PairingFailure.failed("The receiver sent an unexpected frame instead of pair-done")
        }
        var plain = try open(box, key: key, type: "pair-done")
        defer { plain.resetBytes(in: 0..<plain.count) }
        let inner = try Wire.object(plain, typed: false)
        switch inner["result"] as? String {
        case "declined" where inner.count == 1: return .declined
        case "paired": return .paired(try PairingResult(inner, marker: ("result", "paired")))
        default: throw PairingFailure.failed("The receiver sent an invalid pairing result")
        }
    }

    // HKDF-SHA256(ikm = K_shared, salt = n, info = label + " c2s" | " s2c", L = 32).
    static func keys(sharedSecret: Data, nonce: Data) -> (c2s: SymmetricKey, s2c: SymmetricKey) {
        (deriveKey(secret: sharedSecret, salt: nonce, info: Data((label + " c2s").utf8)),
         deriveKey(secret: sharedSecret, salt: nonce, info: Data((label + " s2c").utf8)))
    }

    static func deriveKey(secret: Data, salt: Data, info: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info, outputByteCount: 32)
    }

    // ChaCha20-Poly1305 with an all-zero nonce (each key seals exactly one
    // message) and the frame type as AAD; the box is hex(ciphertext || tag).
    static func seal(_ plaintext: Data, key: SymmetricKey, type: String) throws -> String {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: ChaChaPoly.Nonce(data: Data(count: 12)),
                                      authenticating: Data(type.utf8))
        return Wire.hex(box.ciphertext + box.tag)
    }

    static func open(_ box: String, key: SymmetricKey, type: String) throws -> Data {
        guard box.utf8.count >= 32, var sealed = Wire.decodeHex(box) else {
            throw PairingFailure.failed("The receiver sent a malformed sealed box")
        }
        defer { sealed.resetBytes(in: 0..<sealed.count) }
        do {
            let parts = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: Data(count: 12)),
                                                 ciphertext: sealed.prefix(sealed.count - 16), tag: sealed.suffix(16))
            return try ChaChaPoly.open(parts, using: key, authenticating: Data(type.utf8))
        } catch {
            throw PairingFailure.failed("The receiver's \(type) box did not authenticate")
        }
    }

    private static func frame(_ payload: Data) throws -> Data {
        guard payload.count <= maxFrame else { throw PairingFailure.failed("Pairing frame exceeds \(maxFrame) bytes") }
        return try Wire.frame(payload)
    }

    private static func hexField(_ value: Any?, bytes: Int) -> Data? {
        guard let text = value as? String, text.utf8.count == bytes * 2 else { return nil }
        return Wire.decodeHex(text)
    }
}
