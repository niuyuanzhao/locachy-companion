// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

// Codes a person types. The cable session secret is 128 random bits, encoded
// as RFC 4648 base32 (26 characters, no padding, optional '-' separators).
// The LAN pairing code is 8 decimal digits, shown as "1234 5678".
enum PairingCode {
    static let characters = 26
    static let bytes = 16
    static let pairingDigitCount = 8
    private static let maxLine = 256

    // The 8 ASCII digits of a pairing code; spaces, tabs and line ends are
    // ignored. The caller zeroes the result after use.
    static func pairingDigits(_ text: UnsafeBufferPointer<UInt8>) throws -> [UInt8] {
        var digits = [UInt8]()
        digits.reserveCapacity(pairingDigitCount)
        for byte in text {
            switch byte {
            case 0x20, 0x09, 0x0d, 0x0a:
                continue
            case 0x30...0x39 where digits.count < pairingDigitCount:
                digits.append(byte)
            default:
                zero(&digits)
                throw SenderError("The pairing code is 8 digits, like 1234 5678")
            }
        }
        guard digits.count == pairingDigitCount else {
            zero(&digits)
            throw SenderError("The pairing code is 8 digits, like 1234 5678")
        }
        return digits
    }

    static func pairingDigits(_ text: String) throws -> [UInt8] {
        var bytes = Array(text.utf8)
        defer { zero(&bytes) }
        return try bytes.withUnsafeBufferPointer { try pairingDigits($0) }
    }

    // Strict: case-insensitive, '-' and whitespace ignored, exactly 26 symbols,
    // and the two trailing padding bits must be zero (canonical encoding).
    static func decode(_ text: UnsafeBufferPointer<UInt8>) throws -> Data {
        var output = Data(capacity: bytes)
        var accumulator: UInt32 = 0
        var pending = 0
        var symbols = 0
        for byte in text {
            switch byte {
            case 0x2d, 0x20, 0x09, 0x0d, 0x0a:  // '-', space, tab, CR, LF
                continue
            default:
                break
            }
            var value: UInt32
            switch byte {
            case 0x41...0x5a: value = UInt32(byte - 0x41)          // A-Z
            case 0x61...0x7a: value = UInt32(byte - 0x61)          // a-z
            case 0x32...0x37: value = UInt32(byte - 0x32) + 26     // 2-7
            default: throw SenderError("The code contains a character outside base32")
            }
            symbols += 1
            guard symbols <= characters else { throw SenderError("The code is longer than 26 characters") }
            accumulator = (accumulator << 5) | value
            pending += 5
            if pending >= 8 {
                pending -= 8
                output.append(UInt8((accumulator >> UInt32(pending)) & 0xff))
                accumulator &= (1 << UInt32(pending)) - 1
            }
        }
        guard symbols == characters, output.count == bytes, pending == 2, accumulator == 0 else {
            throw SenderError("The code must decode to exactly 16 bytes")
        }
        return output
    }

    // Reads the cable session code from stdin (a terminal gets an echo-free prompt).
    static func read(fd: Int32 = 0) throws -> Data {
        try readLine(fd: fd, prompt: "Enter the 26-character code shown on the LOCachy screen: ", parse: decode)
    }

    // Reads the 8-digit pairing code for `--pair-code -`.
    static func readPairingDigits(fd: Int32 = 0) throws -> [UInt8] {
        try readLine(fd: fd, prompt: "Enter the 8-digit pairing code shown on the LOCachy screen: ", parse: pairingDigits)
    }

    // Reads one line and parses it. The buffer that held the text is zeroed before returning.
    private static func readLine<T>(fd: Int32, prompt: String, parse: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        var line = [UInt8](repeating: 0, count: maxLine)
        defer { zero(&line) }
        if isatty(fd) == 1 {
            let tty = open("/dev/tty", O_RDWR | O_NOCTTY)
            guard tty >= 0 else { throw SenderError("No terminal is available for the code prompt") }
            defer { close(tty) }
            var original = termios()
            guard tcgetattr(tty, &original) == 0 else { throw SenderError("Cannot read terminal settings") }
            var quiet = original
            quiet.c_lflag &= ~tcflag_t(ECHO)
            guard tcsetattr(tty, TCSAFLUSH, &quiet) == 0 else { throw SenderError("Cannot disable terminal echo") }
            defer {
                tcsetattr(tty, TCSAFLUSH, &original)
                _ = write(tty, "\n", 1)
            }
            let text = Array(prompt.utf8)
            _ = text.withUnsafeBufferPointer { write(tty, $0.baseAddress, $0.count) }
            return try readLine(from: tty, into: &line, parse: parse)
        }
        return try readLine(from: fd, into: &line, parse: parse)
    }

    private static func readLine<T>(from fd: Int32, into line: inout [UInt8],
                                    parse: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        var count = 0
        var byte: UInt8 = 0
        while true {
            let got = Darwin.read(fd, &byte, 1)
            if got < 0 && errno == EINTR { continue }
            guard got == 1 else { break }
            if byte == 0x0a { break }
            guard count < line.count else { throw SenderError("The code line is too long") }
            line[count] = byte
            count += 1
        }
        return try line.withUnsafeBufferPointer { buffer in
            try parse(UnsafeBufferPointer(rebasing: buffer[0..<count]))
        }
    }

    static func zero<T: FixedWidthInteger>(_ values: inout [T]) {
        values.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    }
}
