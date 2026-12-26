// SPDX-License-Identifier: GPL-3.0-or-later
// The picture itself: one stream pixel on one screen pixel, top left, on black.
import AppKit
import CoreVideo
import Metal
import QuartzCore

// Why a Metal layer and not AVSampleBufferDisplayLayer: that one decodes and
// queues by itself, never says when (or whether) one picture reached the
// screen, which frameShown has to, and its Y'CbCr conversion is its own. Here
// the queue is ours: a picture is drawn when it is decoded and shown at the
// next refresh (displaySyncEnabled, so never torn). Three drawables, so that
// drawing never waits for the one on the screen; the sender's frame window
// (Wire.frameWindow) bounds what is under way, not the number of drawables.
final class ViewerSurface {
    enum Step {
        case committed // On its way to the screen; possibly again, when it is drawn again.
        case presented // It was on the screen.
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
    struct Colour { float3x3 matrix; float3 offset; float2 chromaScale; };
    vertex float4 cover(uint corner [[vertex_id]]) {
        return float4(corner == 1 ? 3 : -1, corner == 2 ? -3 : 1, 0, 1);
    }
    // Luma is read, never sampled. Chroma at 4:4:4 lands on its own sample's
    // centre, so it is read unchanged too; at 4:2:0 it lies between two pixels,
    // as the sender averaged it.
    fragment float4 colour_of(float4 at [[position]], constant Colour &colour [[buffer(0)]],
                            texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        constexpr sampler between(coord::pixel, address::clamp_to_edge, filter::linear);
        float3 ycc = float3(luma.read(uint2(at.xy)).r, chroma.sample(between, at.xy * colour.chromaScale).rg);
        return float4(saturate(colour.matrix * (ycc - colour.offset)), 1);
    }
    """

    let layer = CAMetalLayer()
    private let queue = DispatchQueue(label: "locachy.viewer.render", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let commands: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let textures: CVMetalTextureCache

    private let lock = NSLock()
    private var waiting: Picture?
    private var last: Picture? // For drawing again when the window has changed.
    private var drawableSize = CGSize.zero
    private var visible = false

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

    // The view's size in pixels. Main thread; draws the last picture again.
    func resize(_ size: CGSize, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsScale = scale
        CATransaction.commit()
        lock.lock()
        let changed = drawableSize != size
        drawableSize = size
        lock.unlock()
        if changed { drawAgain() }
    }

    // A hidden window or a sleeping display takes no drawables and calls no handlers.
    func setVisible(_ on: Bool) {
        lock.lock()
        let changed = visible != on
        visible = on
        lock.unlock()
        if changed && on { drawAgain() }
    }

    // The newest picture wins; one that still waits for its turn is dropped.
    func show(_ picture: Picture) {
        lock.lock()
        let replaced = waiting
        waiting = picture
        lock.unlock()
        replaced?.report(.dropped)
        queue.async { self.draw(again: false) }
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
        let picture = last
        lock.unlock()
        guard let drawable, let buffer = commands.makeCommandBuffer(), encode(picture, on: drawable.texture, buffer) else {
            fresh?.report(.dropped)
            return
        }
        if let picture {
            // 0: skipped, because a newer one was there in time. A picture drawn
            // again is reported again: the first time may have been while hidden.
            drawable.addPresentedHandler { picture.report($0.presentedTime > 0 ? .presented : .dropped) }
        }
        buffer.present(drawable)
        buffer.commit()
        picture?.report(.committed)
    }

    private func encode(_ picture: Picture?, on target: MTLTexture, _ buffer: MTLCommandBuffer) -> Bool {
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
        let width = min(picture.size.width, lumaTexture.width), height = min(picture.size.height, lumaTexture.height)
        var colour = Self.colour(picture.buffer, chroma: chromaTexture, luma: lumaTexture)
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: min(width, target.width), height: min(height, target.height)))
        encoder.setFragmentBytes(&colour, length: MemoryLayout<ColourMatrix>.stride, index: 0)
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

    // VideoToolbox attaches what the stream's VUI says; without it: BT.709, limited range.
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
        return ColourMatrix(standard, fullRange: full,
                            chromaScale: SIMD2(chroma.width == luma.width ? 1 : 0.5, chroma.height == luma.height ? 1 : 0.5))
    }
}
