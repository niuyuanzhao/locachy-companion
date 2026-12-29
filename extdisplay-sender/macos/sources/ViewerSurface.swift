// SPDX-License-Identifier: GPL-3.0-or-later
// The picture itself: one stream pixel on one screen pixel, top left, on black.
// Only a view larger than the other computer encodes gets it enlarged (StreamSize.shown).
import AppKit
import CoreVideo
import Metal
import QuartzCore

// Why a Metal layer and not AVSampleBufferDisplayLayer: that one decodes and
// queues by itself, never says when (or whether) one picture reached the
// screen, which frameShown has to, and its Y'CbCr conversion is its own. Here
// a picture is drawn as soon as it is decoded and shown at a refresh
// (displaySyncEnabled, so never torn): the next one in full screen, where the
// drawable goes to the display directly, and one later in a window, which the
// WindowServer puts together first. CAMetalDisplayLink would cost more: on
// macOS 27 its drawables are for a refresh 3 (at 60 Hz) to 5 (at 120 Hz) ahead,
// and preferredFrameLatency is only a wish.
// In a window a drawable is busy for up to three refreshes, one or two on its
// way and one on the glass, so three are the fewest that show a picture at
// every refresh. When all are busy the newest picture waits in nextDrawable,
// and GlassQueue keeps those already drawn from waiting behind each other.
final class ViewerSurface {
    enum Step {
        case committed // On its way to the screen; possibly again, when it is drawn again.
        case presented(TimeInterval) // It came on the screen, in host time.
        case dropped   // It was not, and will not be unless it is drawn again.
    }

    // It reports to the session it came from, also after another one has taken
    // the window over. Called on any queue.
    struct Picture {
        let buffer: CVPixelBuffer
        let size: StreamSize
        let report: (Step) -> Void
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Colour { float3x3 matrix; float3 offset; float2 chromaScale; float2 chromaOffset; };
    struct Scaling {
        float2 reduced;
        float2 phaseOffset;
        int2 maxLuma;
        int2 maxChroma;
    };
    vertex float4 cover(uint corner [[vertex_id]]) {
        return float4(corner == 1 ? 3 : -1, corner == 2 ? -3 : 1, 0, 1);
    }
    // Six-tap Lanczos-3 weights for fractional offset f in [0, 1), taps k = -2..3.
    // sin(pi*(f-k)) = (-1)^k * sin(pi*f); the common sin(pi*f) factor cancels on
    // normalization, leaving one sincos(pi*f/3) evaluation per axis.
    static inline void lanczos3_weights(float f, thread float w[6]) {
        if (f < 1e-5f) {
            w[0] = 0.0f; w[1] = 0.0f; w[2] = 1.0f; w[3] = 0.0f; w[4] = 0.0f; w[5] = 0.0f;
            return;
        }
        if (f > 1.0f - 1e-5f) {
            w[0] = 0.0f; w[1] = 0.0f; w[2] = 0.0f; w[3] = 1.0f; w[4] = 0.0f; w[5] = 0.0f;
            return;
        }
        float c;
        float s = sincos(f * 1.0471975512f, c); // pi / 3
        constexpr float h = 0.8660254037844386f;
        float hs = 0.5f * s;
        float hc = h * c;
        float t0 = f + 2.0f, t1 = f + 1.0f, t2 = f, t3 = f - 1.0f, t4 = f - 2.0f, t5 = f - 3.0f;
        w[0] = (-hs + hc) / (t0 * t0);
        w[1] = (-hs - hc) / (t1 * t1);
        w[2] = ( s      ) / (t2 * t2);
        w[3] = (-hs + hc) / (t3 * t3);
        w[4] = (-hs - hc) / (t4 * t4);
        w[5] = ( s      ) / (t5 * t5);
        float inv = 1.0f / (w[0] + w[1] + w[2] + w[3] + w[4] + w[5]);
        for (int i = 0; i < 6; ++i) w[i] *= inv;
    }
    static inline float lanczos3_luma(texture2d<float> tex, float2 from, int2 maxCoord) {
        float2 p = from - 0.5f;
        int2 base = int2(floor(p));
        float2 f = p - float2(base);
        float wx[6], wy[6];
        lanczos3_weights(f.x, wx);
        lanczos3_weights(f.y, wy);
        uint xs[6];
        for (int i = 0; i < 6; ++i) xs[i] = uint(clamp(base.x + i - 2, 0, maxCoord.x));
        float sum = 0.0f;
        for (int j = 0; j < 6; ++j) {
            uint y = uint(clamp(base.y + j - 2, 0, maxCoord.y));
            float row = 0.0f;
            for (int i = 0; i < 6; ++i) row += wx[i] * tex.read(uint2(xs[i], y)).r;
            sum += wy[j] * row;
        }
        return sum;
    }
    static inline float2 lanczos3_chroma(texture2d<float> tex, float2 from, int2 maxCoord) {
        float2 p = from - 0.5f;
        int2 base = int2(floor(p));
        float2 f = p - float2(base);
        float wx[6], wy[6];
        lanczos3_weights(f.x, wx);
        lanczos3_weights(f.y, wy);
        uint xs[6];
        for (int i = 0; i < 6; ++i) xs[i] = uint(clamp(base.x + i - 2, 0, maxCoord.x));
        float2 sum = float2(0.0f);
        for (int j = 0; j < 6; ++j) {
            uint y = uint(clamp(base.y + j - 2, 0, maxCoord.y));
            float2 row = float2(0.0f);
            for (int i = 0; i < 6; ++i) row += wx[i] * tex.read(uint2(xs[i], y)).rg;
            sum += wy[j] * row;
        }
        return sum;
    }
    // Luma is read unchanged at 1:1, and grid-aligned Lanczos-3 upsampled when the
    // drawable is larger than the stream (scaled desktop backing or encoder-limited full screen).
    // 4:4:4 chroma follows luma; 4:2:0 chroma uses linear filtering between its half-rate samples.
    fragment float4 colour_of(float4 at [[position]], constant Colour &colour [[buffer(0)]],
                            constant Scaling &scaling [[buffer(1)]],
                            texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        constexpr sampler between(coord::pixel, address::clamp_to_edge, filter::linear);
        float2 from = at.xy * scaling.reduced + scaling.phaseOffset;
        bool exact = scaling.reduced.x == 1.0f && scaling.reduced.y == 1.0f
            && scaling.phaseOffset.x == 0.0f && scaling.phaseOffset.y == 0.0f;
        bool fullChroma = colour.chromaScale.x == 1.0f && colour.chromaScale.y == 1.0f;
        float y = exact ? luma.read(uint2(at.xy)).r : lanczos3_luma(luma, from, scaling.maxLuma);
        float2 uv = exact && fullChroma ? chroma.read(uint2(at.xy)).rg
            : (!exact && fullChroma ? lanczos3_chroma(chroma, from, scaling.maxChroma)
                : chroma.sample(between, from * colour.chromaScale + colour.chromaOffset).rg);
        float3 ycc = float3(y, uv);
        return float4(saturate(colour.matrix * (ycc - colour.offset)), 1);
    }
    """

    private struct ScalingUniform {
        var reduced: SIMD2<Float>
        var phaseOffset: SIMD2<Float>
        var maxLuma: SIMD2<Int32>
        var maxChroma: SIMD2<Int32>
    }

    let layer = CAMetalLayer()
    private let queue = DispatchQueue(label: "locachy.viewer.render", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let commands: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let textures: CVMetalTextureCache

    private let lock = NSLock()
    private var waiting: Picture?
    private var last: Picture? // For drawing again when the window has changed.
    private var drawableSize = CGSize.zero
    private var physicalSize = CGSize.zero
    private var upscale = CGSize(width: 1, height: 1)
    private var phaseOffset = CGPoint.zero
    private var limit: StreamLimit?
    private var refresh: TimeInterval = 1 / 60
    private var visible = false
    private var glass = GlassQueue()
    private var underWay = 0 // Drawn, not on the glass yet.
    private var turn = 0     // Counts the times the window was hidden or seen again: no report comes from a hidden one.
    private var missed = false // macOS had no drawable for a whole second.

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else {
            throw SenderError("This Mac has no usable Metal device")
        }
        self.commands = commands
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "cover")
        descriptor.fragmentFunction = library.makeFunction(name: "colour_of")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw SenderError("Metal has no texture cache")
        }
        textures = cache
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3
        // The stream carries the other desktop's sRGB values.
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // Until a picture of the new size comes, the last one stays 1:1 at the top left.
        layer.contentsGravity = .topLeft
        layer.backgroundColor = .black
    }

    // The drawable size, physical stream pixel size, per-axis stream-to-drawable
    // upscale factors, global physical-grid phase offset, and screen refresh interval.
    func resize(_ size: CGSize, physical: CGSize, upscale: CGSize, phaseOffset: CGPoint,
                limit: StreamLimit?, scale: CGFloat, fullScreen: Bool, refresh: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsScale = scale
        layer.contentsGravity = fullScreen ? .resize : .topLeft
        CATransaction.commit()
        lock.lock()
        let changed = drawableSize != size || physicalSize != physical
            || abs(self.upscale.width - upscale.width) > 1e-6 || abs(self.upscale.height - upscale.height) > 1e-6
            || abs(self.phaseOffset.x - phaseOffset.x) > 1e-6 || abs(self.phaseOffset.y - phaseOffset.y) > 1e-6
            || limit != self.limit
        if changed || refresh != self.refresh { glass = GlassQueue() } // Another way to the glass, maybe.
        (drawableSize, physicalSize, self.upscale, self.phaseOffset, self.limit, self.refresh) = (size, physical, upscale, phaseOffset, limit, refresh)
        lock.unlock()
        if changed { drawAgain() }
    }

    // Repositioning a window on a scaled display changes its phase relative to
    // the display's physical pixel grid without changing stream dimensions.
    func setPhaseOffset(_ phaseOffset: CGPoint) {
        lock.lock()
        let changed = abs(self.phaseOffset.x - phaseOffset.x) > 1e-6 || abs(self.phaseOffset.y - phaseOffset.y) > 1e-6
        self.phaseOffset = phaseOffset
        lock.unlock()
        if changed { drawAgain() }
    }

    // A hidden window or a sleeping display takes no drawables and calls no handlers.
    func setVisible(_ on: Bool) {
        lock.lock()
        let changed = visible != on
        visible = on
        if changed { (glass, underWay, missed, turn) = (GlassQueue(), 0, false, turn + 1) }
        lock.unlock()
        if changed && on { drawAgain() }
    }

    // The newest picture wins; one that still waits for its turn is dropped.
    func show(_ picture: Picture) {
        lock.lock()
        let replaced = waiting, givesWay = glass.leavesOut(behind: underWay > 0), refresh = self.refresh
        waiting = picture
        lock.unlock()
        replaced?.report(.dropped)
        guard givesWay else {
            queue.async { self.draw(again: false) }
            return
        }
        // It would only queue. The next one is a refresh away; if none comes
        // by then it is this one's turn, for the refresh it would have had anyway.
        queue.asyncAfter(deadline: .now() + 1.25 * refresh) { self.draw(again: false) }
    }

    func drawAgain() { queue.async { self.draw(again: true) } }

    // Nothing of the other computer stays here (it was locked, or the view ended).
    func forget() {
        lock.lock()
        let replaced = waiting
        (waiting, last) = (nil, nil)
        lock.unlock()
        replaced?.report(.dropped)
        drawAgain()
    }

    // `again`: the last picture too, not only one that was not shown yet.
    private func draw(again: Bool) {
        lock.lock()
        let size = drawableSize, ready = visible && size.width >= 1 && size.height >= 1, due = again || waiting != nil
        lock.unlock()
        guard due else { return } // An earlier turn has already taken it.
        var drawable: CAMetalDrawable?
        if ready {
            if layer.drawableSize != size { layer.drawableSize = size }
            drawable = layer.nextDrawable()
        }
        // Taken only now, so that waiting for a drawable never shows an older picture.
        lock.lock()
        let fresh = waiting
        if let fresh { (waiting, last) = (nil, fresh) }
        let picture = last, physical = physicalSize, upscale = self.upscale, phase = self.phaseOffset,
            limit = self.limit, behind = underWay > 0, turn = self.turn
        missed = ready && drawable == nil
        lock.unlock()
        guard let drawable, let buffer = commands.makeCommandBuffer(),
              encode(picture, physical: physical, upscale: upscale, phaseOffset: phase, limit: limit, on: drawable.texture, buffer) else {
            fresh?.report(.dropped)
            return
        }
        lock.lock()
        if turn == self.turn { underWay += 1 }
        lock.unlock()
        let drawn = CACurrentMediaTime()
        drawable.addPresentedHandler { [weak self] in
            // 0: skipped, because a newer one was there in time. A picture drawn
            // again is reported again: the first time may have been while hidden.
            let time = $0.presentedTime
            self?.reached(turn, after: time > 0 ? time - drawn : nil, behind: behind)
            picture?.report(time > 0 ? .presented(time) : .dropped)
        }
        buffer.present(drawable)
        buffer.commit()
        picture?.report(.committed)
    }

    // A drawn picture is on the glass, or was skipped.
    private func reached(_ turn: Int, after delay: TimeInterval?, behind: Bool) {
        lock.lock()
        guard turn == self.turn else { lock.unlock(); return }
        underWay = max(0, underWay - 1)
        if let delay { glass.reached(after: delay, behind: behind, refresh: refresh) }
        // There are drawables again, and what is on the screen is not the last picture.
        let again = missed
        missed = false
        lock.unlock()
        if again { drawAgain() }
    }

    private func encode(_ picture: Picture?, physical: CGSize, upscale: CGSize, phaseOffset: CGPoint, limit: StreamLimit?,
                        on target: MTLTexture, _ buffer: MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let picture else { // Black only.
            buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
            return true
        }
        guard let luma = texture(picture.buffer, plane: 0, .r8Unorm), let chroma = texture(picture.buffer, plane: 1, .rg8Unorm),
              let lumaTexture = CVMetalTextureGetTexture(luma), let chromaTexture = CVMetalTextureGetTexture(chroma),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        let viewPhysical = physical.width >= 1 && physical.height >= 1
            ? physical : CGSize(width: target.width, height: target.height)
        let shownPhysical = picture.size.shown(in: viewPhysical, limit: limit)
        let physicalOneToOne = abs(shownPhysical.width - Double(picture.size.width)) < 1e-3
            && abs(shownPhysical.height - Double(picture.size.height)) < 1e-3
        let scaledBacking = upscale.width > 1.0 + 1e-4 || upscale.height > 1.0 + 1e-4
        let align = scaledBacking && physicalOneToOne
        let shown = CGSize(width: shownPhysical.width * upscale.width, height: shownPhysical.height * upscale.height)
        let across = Double(picture.size.width) / shown.width, down = Double(picture.size.height) / shown.height
        let pxOffX = align ? Double(phaseOffset.x) : 0.0
        let pxOffY = align ? Double(phaseOffset.y) : 0.0
        // When phaseOffset < 0, the aligned stream ends slightly past shown.width by up to 0.5 physical pixels.
        let rightBound = (Double(picture.size.width) - pxOffX) / across
        let bottomBound = (Double(picture.size.height) - pxOffY) / down
        let width = min(rightBound, Double(lumaTexture.width) / across, Double(target.width))
        let height = min(bottomBound, Double(lumaTexture.height) / down, Double(target.height))
        var colour = Self.colour(picture.buffer, chroma: chromaTexture, luma: lumaTexture)
        var scaling = ScalingUniform(
            reduced: SIMD2(Float(across), Float(down)),
            phaseOffset: SIMD2(Float(pxOffX), Float(pxOffY)),
            maxLuma: SIMD2(Int32(max(0, min(picture.size.width, lumaTexture.width) - 1)),
                           Int32(max(0, min(picture.size.height, lumaTexture.height) - 1))),
            maxChroma: SIMD2(Int32(max(0, min(picture.size.width, chromaTexture.width) - 1)),
                             Int32(max(0, min(picture.size.height, chromaTexture.height) - 1)))
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: max(1, width), height: max(1, height), znear: 0, zfar: 1))
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: max(1, min(Int(ceil(width)), target.width)),
                                               height: max(1, min(Int(ceil(height)), target.height))))
        encoder.setFragmentBytes(&colour, length: MemoryLayout<ColourMatrix>.stride, index: 0)
        encoder.setFragmentBytes(&scaling, length: MemoryLayout<ScalingUniform>.stride, index: 1)
        encoder.setFragmentTexture(lumaTexture, index: 0)
        encoder.setFragmentTexture(chromaTexture, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        // The GPU still reads both, and the decoder must not reuse the buffer meanwhile.
        buffer.addCompletedHandler { _ in withExtendedLifetime((luma, chroma, picture.buffer)) {} }
        return true
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, textures, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, plane),
            CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture)
        return texture
    }

    private static let warnDV420: Void = {
        SenderLog.info("DV420 uses field-dependent chroma siting; using progressive Left siting instead")
    }()

    // Prefer the decoded buffer's metadata. Without a matrix attachment, use BT.709.
    private static func colour(_ buffer: CVPixelBuffer, chroma: MTLTexture, luma: MTLTexture) -> ColourMatrix {
        let named = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let standard: ColourMatrix.Standard
        switch named {
        case String(kCVImageBufferYCbCrMatrix_ITU_R_601_4): standard = .bt601
        case String(kCVImageBufferYCbCrMatrix_ITU_R_2020): standard = .bt2020
        default: standard = .bt709
        }
        let full = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange]
            .contains(CVPixelBufferGetPixelFormatType(buffer))
        let scale = SIMD2<Float>(chroma.width == luma.width ? 1 : 0.5, chroma.height == luma.height ? 1 : 0.5)
        let location = scale == SIMD2(1, 1) ? nil
            : CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        if location == String(kCVImageBufferChromaLocation_DV420) { _ = warnDV420 }
        return ColourMatrix(standard, fullRange: full, chromaScale: scale, chromaLocation: location)
    }
}
