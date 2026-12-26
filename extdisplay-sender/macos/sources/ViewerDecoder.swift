// SPDX-License-Identifier: GPL-3.0-or-later
// H.264 and HEVC access units to pixel buffers through VideoToolbox.
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// Confined to its caller's queue; `output` is called on VideoToolbox's.
final class ViewerDecoder {
    enum Submission: Equatable {
        case decoding // `output` follows; pass what it says to `finished`.
        case dropped(Loss)
    }

    // What a lost picture calls for.
    enum Loss: Equatable {
        case none             // A keyframe is already awaited.
        case keyframe(String) // Ask for one.
        case unusable(String) // Not a picture, or two keyframes in a row did not decode: asking again would go on for ever.
    }

    private var codec = StreamCodec.h264
    private var parameterSets: [Data] = []
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var needsKeyframe = true
    private var keyframe = 0 // The frame every usable picture builds on; Int.max while one is awaited after a loss.
    private var keyframeLost = false
    // Set when this Mac has no hardware for this stream and decodes it in software.
    private(set) var software = false

    deinit { invalidate() }

    // A keyframe with its parameter sets follows every streamConfig.
    func configure(codec: StreamCodec) {
        if codec != self.codec { invalidate(); parameterSets = [] }
        self.codec = codec
        needsKeyframe = true
    }

    // `id` counts the video messages.
    func decode(_ payload: Data, id: Int, output: @escaping (CVPixelBuffer?, OSStatus) -> Void) -> Submission {
        guard let unit = AccessUnit(payload, codec: codec) else {
            return .dropped(.unusable("The stream carries something that is not a \(codec.rawValue) picture"))
        }
        if needsKeyframe {
            guard unit.keyframe else { return .dropped(.none) }
            keyframe = id
        }
        do {
            if !unit.parameterSets.isEmpty && unit.parameterSets != parameterSets {
                try replaceFormat(unit.parameterSets)
            }
            let session = try self.session ?? openSession()
            let sample = try sampleBuffer(unit.sample)
            // Without temporal processing no picture is held back to reorder it, and without the 1x
            // playback hint the decoder does not slow down to save power.
            let status = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: ._EnableAsynchronousDecompression, infoFlagsOut: nil
            ) { status, _, image, _, _ in output(status == noErr ? image : nil, status) }
            guard status == noErr else { throw SenderError("VideoToolbox refused a frame (\(status))") }
            needsKeyframe = false
            return .decoding
        } catch { return .dropped(lost(id, String(describing: error))) }
    }

    // A picture that builds on a lost one would be wrong. Nil: it can be shown.
    func finished(_ id: Int, decoded: Bool, _ status: OSStatus) -> Loss? {
        guard decoded else { return lost(id, "VideoToolbox could not decode a frame (\(status))") }
        guard id >= keyframe else { return Loss.none }
        keyframeLost = false
        return nil
    }

    private func lost(_ id: Int, _ reason: String) -> Loss {
        let wasKeyframe = id == keyframe
        // Frames submitted after a lost one fail too, and a keyframe is on its way for them.
        guard wasKeyframe || (!needsKeyframe && id > keyframe) else { return .none }
        invalidate()
        (needsKeyframe, keyframe) = (true, Int.max)
        guard wasKeyframe else { return .keyframe(reason) }
        defer { keyframeLost = true }
        return keyframeLost ? .unusable(reason) : .keyframe(reason)
    }

    // The view has ended. Every submitted frame still gives its output first.
    func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func replaceFormat(_ sets: [Data]) throws {
        let created = try Self.formatDescription(codec, sets)
        parameterSets = sets
        format = created
        if let session, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: created) { invalidate() }
    }

    private func openSession() throws -> VTDecompressionSession {
        guard let format else { throw SenderError("The keyframe has no parameter sets") }
        do {
            let created = try Self.session(format, hardware: true)
            (session, software) = (created, false)
            return created
        } catch {
            // No hardware for this codec at this size: still a picture, and the window says so.
            guard let created = try? Self.session(format, hardware: false) else { throw error }
            SenderLog.info("Decoding in software: \(error)")
            (session, software) = (created, true)
            return created
        }
    }

    private func sampleBuffer(_ bytes: Data) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        var size = bytes.count
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              bytes.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }) == noErr,
              CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { throw SenderError("Could not build a sample of \(size) bytes") }
        return sample
    }

    static func formatDescription(_ codec: StreamCodec, _ sets: [Data]) throws -> CMVideoFormatDescription {
        let pointers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: copy, count: set.count)
            return copy
        }
        defer { pointers.forEach { $0.deallocate() } }
        let bases = pointers.map { UnsafePointer($0) }, sizes = sets.map(\.count)
        var format: CMVideoFormatDescription?
        let status = codec == .h264
            ? CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: bases,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            : CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: bases,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        guard status == noErr, let format else { throw SenderError("Unusable \(codec.rawValue) parameter sets (\(status))") }
        return format
    }

    // The stream's own chroma and range, so VideoToolbox converts nothing.
    static func pixelFormat(_ format: CMVideoFormatDescription) -> OSType {
        let full = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool ?? false
        let atoms = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        // ISO/IEC 14496-15, HEVCDecoderConfigurationRecord: byte 16 ends in chromaFormat.
        if let record = atoms?["hvcC"] as? Data, record.count > 16, record[record.startIndex + 16] & 3 == 3 {
            return full ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
        }
        return full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    static func session(_ format: CMVideoFormatDescription, hardware: Bool) throws -> VTDecompressionSession {
        let key = hardware ? kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder
            : kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder
        let buffers: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat(format),
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: [key: hardware] as CFDictionary,
            imageBufferAttributes: buffers as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else {
            let size = CMVideoFormatDescriptionGetDimensions(format)
            throw SenderError("This Mac has no \(hardware ? "hardware " : "")decoder for this stream at \(size.width) x \(size.height) (\(status))")
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return session
    }
}

// What this Mac decodes in hardware, as hello names it.
enum ViewerCapabilities {
    // Measured once, on the first use; takes a moment, so never on the main thread.
    static let videoCaps: [String] = {
        var caps: [String] = []
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            do {
                try proveHEVC444()
                caps.append("hevc444")
            } catch { SenderLog.info("HEVC 4:4:4 is not offered: \(error)") }
            caps.append("hevc420")
        }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) { caps.append("h264") }
        SenderLog.info("Hardware video decoding: \(caps.isEmpty ? "none" : caps.joined(separator: ", "))")
        // Without any hardware H.264 is what every Mac decodes in software.
        return caps.isEmpty ? ["h264"] : caps
    }()

    // VideoToolbox only answers for a whole codec, not for a chroma format, so
    // do it once: encode columns that differ in colour alone, decode them with
    // hardware required, and look whether neighbours still differ. In 4:2:0 a
    // pair of columns shares one colour.
    private static func proveHEVC444() throws {
        let side = 256
        let image = try colourColumns(side)
        var created: VTCompressionSession?
        guard VTCompressionSessionCreate(
                allocator: nil, width: Int32(side), height: Int32(side), codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created) == noErr,
              let encoder = created else { throw SenderError("no HEVC encoder makes the test picture") }
        defer { VTCompressionSessionInvalidate(encoder) }
        guard VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ProfileLevel,
                                   value: "HEVC_Main444_AutoLevel" as CFString) == noErr else {
            throw SenderError("the HEVC encoder has no 4:4:4 profile for the test picture")
        }
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_Quality, value: 1 as CFNumber)

        var encoded: CMSampleBuffer?
        let time = CMTime(value: 0, timescale: 60)
        let submitted = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: image, presentationTimeStamp: time, duration: .invalid,
            frameProperties: nil, infoFlagsOut: nil) { status, _, sample in encoded = status == noErr ? sample : nil }
        // Returns only after the handler above has run.
        guard submitted == noErr, VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) == noErr,
              let sample = encoded, let format = CMSampleBufferGetFormatDescription(sample) else {
            throw SenderError("the test picture could not be encoded")
        }
        guard [kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange]
            .contains(ViewerDecoder.pixelFormat(format)) else { throw SenderError("the test picture was encoded without 4:4:4") }

        let decoder = try ViewerDecoder.session(format, hardware: true)
        defer { VTDecompressionSessionInvalidate(decoder) }
        var decoded: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in decoded = status == noErr ? image : nil
        }
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        guard status == noErr, let decoded else { throw SenderError("the hardware decoder did not decode it (\(status))") }
        guard columnsDiffer(decoded, side) else { throw SenderError("the hardware decoder lost colour resolution") }
    }

    // Alternating red and blue columns, one pixel wide.
    private static func colourColumns(_ side: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &created)
        guard let buffer = created, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw SenderError("no memory for the test picture")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<side {
            let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<side { row[x] = x.isMultiple(of: 2) ? 0xffff_0000 : 0xff00_00ff }
        }
        return buffer
    }

    private static func columnsDiffer(_ buffer: CVPixelBuffer, _ side: Int) -> Bool {
        guard CVPixelBufferGetPlaneCount(buffer) == 2, CVPixelBufferGetWidthOfPlane(buffer, 1) == side,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return false }
        let row = (base + side / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        // Red and blue are 138 steps of Cb apart; compression may cost some of it.
        return stride(from: side / 4, to: side * 3 / 4, by: 2).allSatisfy { x in
            abs(Int(row[2 * x]) - Int(row[2 * (x + 1)])) > 64
        }
    }
}
