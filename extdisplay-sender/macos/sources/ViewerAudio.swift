// SPDX-License-Identifier: GPL-3.0-or-later
// The sound of a view: its messages, a small buffer that follows the clock of
// the other computer, and the player.
import AudioToolbox
import Foundation
import os

// "LAU1", the position of the first frame (big endian, it wraps), then frames
// of two 16-bit samples. A frame is one sample for each ear.
struct SoundMessage {
    static let format = "pcm-s16le-48000-2"

    let position: UInt32
    let samples: Data

    init?(_ payload: Data) {
        let at = payload.startIndex + AccessUnit.soundMagic.count
        guard AccessUnit.isSound(payload), payload.count > 8, payload.count.isMultiple(of: 4) else { return nil }
        position = payload[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) }
        samples = payload[(at + 4)...]
    }
}

// Sound between the connection and the loudspeaker; every count is in frames.
// Messages come unevenly, and the two computers' clocks run at slightly
// different speeds, so `read` also says how fast to play: up to half a percent
// faster or slower keeps what is left after a read at `spare`. Every start,
// end and join is a fade, never a step in the signal.
struct SoundBuffer {
    static let rate = 48_000
    static let fade = 240                     // 5 ms
    static let spares = 480.0...9600.0        // 10 ms, which with a read of the device is about 20, to 200 ms
    static let mostGrowth = 960.0             // Of `spare` for one underrun.
    static let shrinking = 0.0001             // Of `spare` for each frame played: 1 ms in 10 s.
    static let excess = 1920                  // 40 ms too much are skipped; following the clock would take too long.
    private static let capacity = 1 << 16, mask = capacity - 1

    private var ring = [Float](repeating: 0, count: 2 * Self.capacity)
    private var begin = 0, end = 0            // What waits, counted on and on.
    private var next: UInt32?                 // The position that continues what is here.
    private var playing = false
    private var ranDry = false
    private var silent = 0                    // Since it ran dry.
    private var last: (left: Float, right: Float) = (0, 0), fading = 0 // What the signal ends with.
    private var drift = 0.0                   // Smoothed: how much more than `spare` is left after a read.
    private(set) var spare = Self.spares.lowerBound
    private(set) var underruns = 0

    var level: Int { end - begin }

    mutating func write(_ message: SoundMessage) {
        let count = message.samples.count / 4
        let joined = next == nil || next == message.position
        next = message.position &+ UInt32(truncatingIfNeeded: count)
        if !joined {
            let tail = min(Self.fade, level)
            ramp(end - tail, tail) { 1 - $0 }
        }
        // The positions run on through the other computer's own silence: only what
        // continues the last frame came late.
        if ranDry, joined {
            underruns += 1
            spare = min(Self.spares.upperBound, spare + min(Double(silent + Self.fade), Self.mostGrowth))
        }
        ranDry = false
        message.samples.withUnsafeBytes { bytes in
            for frame in 0..<count {
                let at = 2 * ((end + frame) & Self.mask)
                for ear in 0..<2 {
                    let sample = bytes.loadUnaligned(fromByteOffset: 4 * frame + 2 * ear, as: Int16.self)
                    ring[at + ear] = Float(Int16(littleEndian: sample)) / 32768
                }
            }
        }
        end += count
        begin = max(begin, end - Self.capacity)
        if !joined { ramp(end - count, min(Self.fade, count)) { $0 } }
    }

    // Fills both ears and returns the speed for what follows, 1 being the frames' own.
    mutating func read(_ count: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) -> Double {
        let target = count + Int(spare)
        if !playing, fading == 0, level >= target {
            begin = end - target // Older sound would only be late from now on.
            ramp(begin, Self.fade) { $0 }
            (playing, drift) = (true, 0)
        } else if playing, level > target + Self.excess {
            skip(level - target)
            drift = 0
        }
        let ready = playing ? min(count, level) : 0
        for frame in 0..<ready {
            let at = 2 * ((begin + frame) & Self.mask)
            (left[frame], right[frame]) = (ring[at], ring[at + 1])
        }
        if ready > 0 { (last, fading) = ((left[ready - 1], right[ready - 1]), Self.fade) }
        let over = level - target
        begin += ready
        guard ready < count else {
            spare = max(Self.spares.lowerBound, spare - Double(count) * Self.shrinking)
            drift += (Double(over) - drift) * min(1, Double(count) / Double(Self.rate / 2))
            return 1 + min(0.005, max(-0.005, drift / Double(2 * Self.rate)))
        }
        for frame in ready..<count {
            let share = Float(fading) / Float(Self.fade)
            (left[frame], right[frame]) = (last.left * share, last.right * share)
            fading = max(0, fading - 1)
        }
        if playing { (playing, ranDry, silent) = (false, true, 0) }
        silent += count - ready
        return 1
    }

    // Nothing that was here is played any more.
    mutating func clear() {
        (begin, end, next) = (0, 0, nil)
        (playing, ranDry, fading) = (false, false, 0)
    }

    mutating func takeUnderruns() -> Int {
        defer { underruns = 0 }
        return underruns
    }

    private mutating func ramp(_ from: Int, _ count: Int, _ shape: (Float) -> Float) {
        for frame in 0..<count {
            let at = 2 * ((from + frame) & Self.mask), share = shape(Float(frame) / Float(count))
            ring[at] *= share
            ring[at + 1] *= share
        }
    }

    // From one place to a later one, over a fade.
    private mutating func skip(_ count: Int) {
        for frame in 0..<Self.fade {
            let old = 2 * ((begin + frame) & Self.mask), new = 2 * ((begin + count + frame) & Self.mask)
            let share = Float(frame) / Float(Self.fade)
            for ear in 0..<2 { ring[new + ear] = ring[old + ear] * (1 - share) + ring[new + ear] * share }
        }
        begin += count
    }
}

// Two audio units: Apple's varispeed, which resamples at the speed the buffer
// asks for (as Apple's CAPlayThrough sample follows one device's clock with
// another), and the default output.
final class SoundPlayer {
    private struct State {
        var buffer = SoundBuffer()
        var isOn = false
        var started = false
    }

    // On its own queue: why nothing can be heard, or nil once it can.
    var onFailure: ((String?) -> Void)?

    private let queue = DispatchQueue(label: "locachy.viewer.sound", qos: .userInitiated)
    // Taken by the device's thread too: only for the copying of a few milliseconds of sound.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    // On `queue`; `speed` also on the device's thread, between start and stop.
    private var speed: AudioUnit?, output: AudioUnit?
    private var failure: String?
    private var outputDevice = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                          mScope: kAudioObjectPropertyScopeGlobal,
                                                          mElement: kAudioObjectPropertyElementMain)
    private var deviceChanged: AudioObjectPropertyListenerBlock?

    deinit { close() }

    // Any thread. The device starts with the first message, not before.
    func play(_ on: Bool) {
        let changed = state.withLockUnchecked { state -> Bool in
            guard state.isOn != on else { return false }
            state.isOn = on
            state.started = false
            state.buffer.clear()
            return true
        }
        if changed && !on { queue.async { self.close() } }
    }

    // One message, on the connection's queue. False: it is none.
    func receive(_ payload: Data) -> Bool {
        guard let message = SoundMessage(payload) else { return false }
        let first = state.withLockUnchecked { state -> Bool in
            guard state.isOn else { return false }
            state.buffer.write(message)
            defer { state.started = true }
            return !state.started
        }
        if first { queue.async { self.start() } }
        return true
    }

    func takeUnderruns() -> Int { state.withLockUnchecked { $0.buffer.takeUnderruns() } }

    private func start() {
        guard output == nil, state.withLockUnchecked({ $0.isOn }) else { return }
        if deviceChanged == nil {
            // Another device, or the first one: start again on it.
            let changed: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.stop()
                self?.start()
            }
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outputDevice, queue, changed)
            deviceChanged = changed
        }
        let before = failure
        do {
            try open()
            failure = nil
        } catch {
            stop()
            failure = String(describing: error)
        }
        if failure != before { onFailure?(failure) }
    }

    private func open() throws {
        let speed = try Self.unit(kAudioUnitType_FormatConverter, kAudioUnitSubType_Varispeed)
        self.speed = speed
        let output = try Self.unit(kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput)
        self.output = output
        let format = AudioStreamBasicDescription(
            mSampleRate: Double(SoundBuffer.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try Self.set(speed, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, format)
        try Self.set(speed, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, format)
        try Self.set(output, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, format)
        try Self.set(speed, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, UInt32(4096)) // More than any device asks for at once.
        try Self.set(speed, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, AURenderCallbackStruct(
            inputProc: { player, _, _, _, count, data in
                Unmanaged<SoundPlayer>.fromOpaque(player).takeUnretainedValue().fill(Int(count), data)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()))
        try Self.set(output, kAudioUnitProperty_MakeConnection, kAudioUnitScope_Input,
                     AudioUnitConnection(sourceAudioUnit: speed, sourceOutputNumber: 0, destInputNumber: 0))
        try Self.check(AudioUnitInitialize(speed), "the resampler does not start")
        try Self.check(AudioUnitInitialize(output), "this Mac has no usable sound output")
        try Self.check(AudioOutputUnitStart(output), "the sound output does not start")
    }

    // On the device's thread.
    private func fill(_ count: Int, _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data = data.map({ UnsafeMutableAudioBufferListPointer($0) }), data.count == 2, let speed,
              let left = data[0].mData?.assumingMemoryBound(to: Float.self),
              let right = data[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudioUnitErr_FormatNotSupported }
        let rate = state.withLockUnchecked { $0.buffer.read(count, left, right) }
        return AudioUnitSetParameter(speed, kVarispeedParam_PlaybackRate, kAudioUnitScope_Global, 0, Float(rate), 0)
    }

    private func close() {
        stop()
        if failure != nil {
            failure = nil
            onFailure?(nil)
        }
        guard let deviceChanged else { return }
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outputDevice, queue, deviceChanged)
        self.deviceChanged = nil
    }

    // Without its output unit the device's thread never comes to `fill` again.
    private func stop() {
        if let output {
            AudioOutputUnitStop(output)
            AudioUnitUninitialize(output)
            AudioComponentInstanceDispose(output)
        }
        if let speed {
            AudioUnitUninitialize(speed)
            AudioComponentInstanceDispose(speed)
        }
        (speed, output) = (nil, nil)
    }

    private static func unit(_ type: OSType, _ subtype: OSType) throws -> AudioUnit {
        var wanted = AudioComponentDescription(componentType: type, componentSubType: subtype,
                                               componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var unit: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &wanted) else { throw SenderError("macOS has no such audio unit") }
        try check(AudioComponentInstanceNew(component, &unit), "macOS did not make an audio unit")
        guard let unit else { throw SenderError("macOS did not make an audio unit") }
        return unit
    }

    private static func set<Value>(_ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ value: Value) throws {
        try withUnsafeBytes(of: value) {
            try check(AudioUnitSetProperty(unit, property, scope, 0, $0.baseAddress, UInt32($0.count)),
                      "an audio unit refused property \(property)")
        }
    }

    private static func check(_ status: OSStatus, _ failure: String) throws {
        guard status == noErr else { throw SenderError("\(failure) (\(status))") }
    }
}
