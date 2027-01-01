#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreMedia
import CoreVideo
@preconcurrency import MetalKit
import Synchronization
#if os(visionOS)
@preconcurrency import LiveKitWebRTC
#else
@preconcurrency import WebRTC
#endif

public struct VideoQuadUniforms {
    public var scale: SIMD2<Float>
    public var uvMin: SIMD2<Float>
    public var uvMax: SIMD2<Float>
    public var rotationDegrees: UInt32
    public var padding: UInt32 = 0

    public init(
        scale: SIMD2<Float>,
        uvMin: SIMD2<Float>,
        uvMax: SIMD2<Float>,
        rotationDegrees: UInt32,
        padding: UInt32 = 0
    ) {
        self.scale = scale
        self.uvMin = uvMin
        self.uvMax = uvMax
        self.rotationDegrees = rotationDegrees
        self.padding = padding
    }
}

public struct ColorConversionUniforms {
    public var matrix: simd_float3x3
    public var offsets: SIMD3<Float>

    public init(matrix: simd_float3x3, offsets: SIMD3<Float>) {
        self.matrix = matrix
        self.offsets = offsets
    }
}

@MainActor
public final class MetalVideoView: MTKView, MTKViewDelegate, RTCVideoRenderer {
    private final class FrameInbox: @unchecked Sendable {
        struct State {
            var pendingFrame: RTCVideoFrame?
            var displayScheduled = false
        }
        let state = Mutex(State())
    }

    private final class UploadSlot {
        private var textures: [MTLTexture?] = [nil, nil, nil]

        func copyPlane(_ index: Int, device: MTLDevice, format: MTLPixelFormat,
                       width: Int, height: Int, bytes: UnsafeRawPointer?, stride: Int) -> MTLTexture? {
            guard let bytes, width > 0, height > 0 else { return nil }
            if textures[index]?.width != width || textures[index]?.height != height || textures[index]?.pixelFormat != format {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: format, width: width, height: height, mipmapped: false
                )
                descriptor.usage = .shaderRead
                descriptor.storageMode = .shared
                textures[index] = device.makeTexture(descriptor: descriptor)
            }
            guard let texture = textures[index] else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: bytes, bytesPerRow: stride)
            return texture
        }
    }

    private enum Backing {
        case mapped([CVMetalTexture])
        case uploaded(UploadSlot)
    }

    private enum PixelSource {
        case biPlanar(y: MTLTexture, uv: MTLTexture, backing: Backing)
        case bgra(texture: MTLTexture, backing: Backing)
        case triPlanar(y: MTLTexture, u: MTLTexture, v: MTLTexture, backing: Backing)
    }

    nonisolated private let frameInbox = FrameInbox()

    private let commandQueue: MTLCommandQueue?
    private let nv12Pipeline: MTLRenderPipelineState?
    private let i420Pipeline: MTLRenderPipelineState?
    private let bgraPipeline: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private var currentFrame: RTCVideoFrame?
    private var resolvedFrame: ResolvedFrame?
    private var uploadRing = [UploadSlot(), UploadSlot(), UploadSlot()]
    private var uploadIndex = 0

    private var lastCachedWidth = 0
    private var lastCachedHeight = 0
    private var lastCachedFormat: OSType = 0

    public private(set) var drawCallCount = 0
    public private(set) var zeroCopyFrameCount = 0
    public private(set) var i420UploadCount = 0

    public var renderPath: String? {
        switch resolvedFrame?.source {
        case .biPlanar(_, _, .mapped): "NV12 · Zero-copy"
        case .biPlanar(_, _, .uploaded): "NV12 · Upload"
        case .bgra(_, .mapped): "BGRA · Zero-copy"
        case .bgra(_, .uploaded): "BGRA · Upload"
        case .triPlanar: "I420 · Upload"
        case nil: nil
        }
    }

    public init(
        frame frameRect: CGRect = .zero,
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        shaderLibrary: MTLLibrary? = nil
    ) {
        self.commandQueue = device?.makeCommandQueue()
        let library = Self.resolveShaderLibrary(device: device, injected: shaderLibrary)
        if let device, let library {
            self.nv12Pipeline = Self.makePipeline(
                device: device, library: library, fragmentName: "nv12FragmentShader"
            )
            self.i420Pipeline = Self.makePipeline(
                device: device, library: library, fragmentName: "i420FragmentShader"
            )
            self.bgraPipeline = Self.makePipeline(
                device: device, library: library, fragmentName: "bgraFragmentShader"
            )
        } else {
            self.nv12Pipeline = nil
            self.i420Pipeline = nil
            self.bgraPipeline = nil
        }

        if let device {
            var cache: CVMetalTextureCache?
            if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess {
                self.textureCache = cache
            }
        }

        super.init(frame: frameRect, device: device)

        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        #if os(macOS)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        #else
        contentMode = .redraw
        #endif
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        framebufferOnly = true
        delegate = self
        #if os(visionOS)
        updateContentScaleFactor()
        registerForTraitChanges([UITraitDisplayScale.self]) { (self: MetalVideoView, _) in
            self.updateContentScaleFactor()
        }
        #endif
    }

    #if os(visionOS)
    private func updateContentScaleFactor() {
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2.0
        if contentScaleFactor != scale {
            contentScaleFactor = scale
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updateContentScaleFactor()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateContentScaleFactor()
    }
    #endif

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func resolveShaderLibrary(device: MTLDevice?, injected: MTLLibrary?) -> MTLLibrary? {
        if let injected {
            return injected
        }
        guard let device else { return nil }
        if let moduleLibrary = try? device.makeDefaultLibrary(bundle: .module),
           moduleLibrary.makeFunction(name: "videoVertexShader") != nil {
            return moduleLibrary
        }
        if let shaderURL = Bundle.module.url(forResource: "VideoShaders", withExtension: "metal"),
           let source = try? String(contentsOf: shaderURL, encoding: .utf8),
           let sourceLibrary = try? device.makeLibrary(source: source, options: nil),
           sourceLibrary.makeFunction(name: "videoVertexShader") != nil {
            return sourceLibrary
        }
        if let defaultLibrary = device.makeDefaultLibrary(),
           defaultLibrary.makeFunction(name: "videoVertexShader") != nil {
            return defaultLibrary
        }
        return nil
    }

    // The frame's crop and rotation determine the displayed size.
    nonisolated public func setSize(_ size: CGSize) {}

    nonisolated public func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        Self.enqueue(frame, in: frameInbox) { [weak self] in
            self?.flushPendingFrameDisplay()
        }
    }

    nonisolated func makeFrameSink() -> @Sendable (RTCVideoFrame) -> Void {
        let inbox = frameInbox
        return { [weak self] frame in
            Self.enqueue(frame, in: inbox) { [weak self] in
                self?.flushPendingFrameDisplay()
            }
        }
    }

    nonisolated private static func enqueue(
        _ frame: RTCVideoFrame,
        in inbox: FrameInbox,
        notifyMain: @escaping @MainActor @Sendable () -> Void
    ) {
        let shouldSchedule = inbox.state.withLock { state -> Bool in
            state.pendingFrame = frame
            guard !state.displayScheduled else { return false }
            state.displayScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                notifyMain()
            }
        }
    }

    @MainActor
    private func flushPendingFrameDisplay() {
        let hasPendingFrame = frameInbox.state.withLock { state in
            state.displayScheduled = false
            return state.pendingFrame != nil
        }
        guard hasPendingFrame else { return }
        requestDisplay()
    }

    public func clear() {
        frameInbox.state.withLock { state in
            state.pendingFrame = nil
        }
        currentFrame = nil
        resolvedFrame = nil
        requestDisplay()
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        requestDisplay()
    }

    private func requestDisplay() {
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    public func draw(in view: MTKView) {
        guard let commandQueue,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }
        if renderToRenderPass(descriptor: descriptor, targetSize: view.drawableSize, commandBuffer: commandBuffer) {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    @discardableResult
    public func renderToRenderPass(
        descriptor: MTLRenderPassDescriptor,
        targetSize: CGSize,
        commandBuffer: MTLCommandBuffer
    ) -> Bool {
        guard targetSize.width > 0, targetSize.height > 0 else {
            return false
        }

        let pendingFrame = frameInbox.state.withLock { state in
            defer { state.pendingFrame = nil }
            return state.pendingFrame
        }
        if let newFrame = pendingFrame {
            currentFrame = newFrame
            resolvedFrame = nil
        }

        guard let frame = currentFrame else {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                return false
            }
            encoder.endEncoding()
            return true
        }

        if resolvedFrame == nil {
            resolvedFrame = resolveSourceAndUniforms(for: frame)
        }
        guard let resolved = resolvedFrame else { return false }

        let displaySize = Self.rotatedDisplaySize(width: resolved.cropWidth, height: resolved.cropHeight, rotation: frame.rotation)
        let scale = Self.aspectFitScale(drawableSize: targetSize, videoSize: displaySize)
        var quadUniforms = VideoQuadUniforms(
            scale: scale,
            uvMin: resolved.uvMin,
            uvMax: resolved.uvMax,
            rotationDegrees: UInt32(frame.rotation.rawValue)
        )

        let pipeline: MTLRenderPipelineState? = switch resolved.source {
        case .biPlanar: nv12Pipeline
        case .triPlanar: i420Pipeline
        case .bgra: bgraPipeline
        }
        guard let pipeline,
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return false
        }

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&quadUniforms, length: MemoryLayout<VideoQuadUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&quadUniforms, length: MemoryLayout<VideoQuadUniforms>.stride, index: 0)

        switch resolved.source {
        case let .biPlanar(y, uv, _):
            var colorUniforms = resolved.colorUniforms
            encoder.setFragmentTexture(y, index: 0)
            encoder.setFragmentTexture(uv, index: 1)
            encoder.setFragmentBytes(&colorUniforms, length: MemoryLayout<ColorConversionUniforms>.stride, index: 1)
        case let .triPlanar(y, u, v, _):
            var colorUniforms = resolved.colorUniforms
            encoder.setFragmentTexture(y, index: 0)
            encoder.setFragmentTexture(u, index: 1)
            encoder.setFragmentTexture(v, index: 2)
            encoder.setFragmentBytes(&colorUniforms, length: MemoryLayout<ColorConversionUniforms>.stride, index: 1)
        case let .bgra(texture, _):
            encoder.setFragmentTexture(texture, index: 0)
        }

        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        drawCallCount += 1

        commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime(resolved) {}
        }
        return true
    }

    public static func aspectFitScale(drawableSize: CGSize, videoSize: CGSize) -> SIMD2<Float> {
        guard drawableSize.width > 0, drawableSize.height > 0,
              videoSize.width > 0, videoSize.height > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let viewAspect = Float(drawableSize.width / drawableSize.height)
        let videoAspect = Float(videoSize.width / videoSize.height)
        if viewAspect > videoAspect {
            return SIMD2<Float>(videoAspect / viewAspect, 1)
        } else {
            return SIMD2<Float>(1, viewAspect / videoAspect)
        }
    }

    public static func colorUniforms(
        forPixelFormat pixelFormat: OSType,
        ycbcrMatrix: CFString?,
        width: Int,
        height: Int
    ) -> ColorConversionUniforms {
        let isBT709: Bool
        let isBT2020: Bool
        if let ycbcrMatrix {
            if CFEqual(ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                isBT2020 = true
                isBT709 = false
            } else if CFEqual(ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                isBT2020 = false
                isBT709 = false
            } else {
                isBT2020 = false
                isBT709 = true
            }
        } else {
            isBT2020 = false
            isBT709 = width >= 1280 || height >= 720
        }

        let kr: Float
        let kb: Float
        if isBT2020 {
            kr = 0.2627
            kb = 0.0593
        } else if isBT709 {
            kr = 0.2126
            kb = 0.0722
        } else {
            kr = 0.299
            kb = 0.114
        }
        let kg = 1.0 - kr - kb

        let isVideoRange = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let yOffset: Float = isVideoRange ? 16.0 / 255.0 : 0.0
        let chromaOffset: Float = 128.0 / 255.0
        let yScale: Float = isVideoRange ? 255.0 / 219.0 : 1.0
        let cScale: Float = isVideoRange ? 255.0 / 224.0 : 1.0

        let rCr = 2.0 * (1.0 - kr) * cScale
        let gCb = -2.0 * kb * (1.0 - kb) / kg * cScale
        let gCr = -2.0 * kr * (1.0 - kr) / kg * cScale
        let bCb = 2.0 * (1.0 - kb) * cScale

        let matrix = simd_float3x3(columns: (
            SIMD3<Float>(yScale, yScale, yScale),
            SIMD3<Float>(0, gCb, bCb),
            SIMD3<Float>(rCr, gCr, 0)
        ))
        return ColorConversionUniforms(
            matrix: matrix,
            offsets: SIMD3<Float>(yOffset, chromaOffset, chromaOffset)
        )
    }

    private struct ResolvedFrame: @unchecked Sendable {
        let frame: RTCVideoFrame
        let source: PixelSource
        let colorUniforms: ColorConversionUniforms
        let cropWidth: Int
        let cropHeight: Int
        let uvMin: SIMD2<Float>
        let uvMax: SIMD2<Float>
    }

    nonisolated static func visibleCrop(
        _ buffer: RTCCVPixelBuffer, width: Int, height: Int
    ) -> (x: Int, y: Int, width: Int, height: Int) {
        guard buffer.cropWidth > 0, buffer.cropHeight > 0 else { return (0, 0, width, height) }
        let x = max(0, min(Int(buffer.cropX), width - 1))
        let y = max(0, min(Int(buffer.cropY), height - 1))
        return (x, y, min(Int(buffer.cropWidth), width - x), min(Int(buffer.cropHeight), height - y))
    }

    private func resolveSourceAndUniforms(for frame: RTCVideoFrame) -> ResolvedFrame? {
        if let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
            let pb = cvBuffer.pixelBuffer
            let format = CVPixelBufferGetPixelFormatType(pb)
            let bufW = CVPixelBufferGetWidth(pb)
            let bufH = CVPixelBufferGetHeight(pb)
            guard bufW > 0, bufH > 0 else { return nil }

            let (cropX, cropY, cropW, cropH) = Self.visibleCrop(cvBuffer, width: bufW, height: bufH)

            let matrix = Self.ycbcrMatrixAttachment(from: pb)
            let uniforms = Self.colorUniforms(
                forPixelFormat: format, ycbcrMatrix: matrix, width: cropW, height: cropH
            )

            if let source = makeZeroCopySource(pixelBuffer: pb, format: format, width: bufW, height: bufH)
                ?? uploadPixelBuffer(pb, format: format) {
                let uvMin = SIMD2<Float>(Float(cropX) / Float(bufW), Float(cropY) / Float(bufH))
                let uvMax = SIMD2<Float>(Float(cropX + cropW) / Float(bufW), Float(cropY + cropH) / Float(bufH))
                return ResolvedFrame(
                    frame: frame,
                    source: source,
                    colorUniforms: uniforms,
                    cropWidth: cropW,
                    cropHeight: cropH,
                    uvMin: uvMin,
                    uvMax: uvMax
                )
            }

            let isBiPlanarYUV = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let fallbackUniforms = isBiPlanarYUV ? uniforms : Self.colorUniforms(
                forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                width: cropW,
                height: cropH
            )
            return resolvePlanarFrame(frame, uniforms: fallbackUniforms, fallbackWidth: cropW, fallbackHeight: cropH)
        }

        let width = Int(frame.width)
        let height = Int(frame.height)
        guard width > 0, height > 0 else { return nil }
        let uniforms = Self.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ycbcrMatrix: nil,
            width: width,
            height: height
        )
        return resolvePlanarFrame(frame, uniforms: uniforms, fallbackWidth: width, fallbackHeight: height)
    }

    private func resolvePlanarFrame(
        _ frame: RTCVideoFrame,
        uniforms: ColorConversionUniforms,
        fallbackWidth: Int,
        fallbackHeight: Int
    ) -> ResolvedFrame? {
        let sourceFrame = (frame.buffer is RTCYUVPlanarBuffer) ? frame : frame.newI420()
        guard let planarBuffer = sourceFrame.buffer as? RTCYUVPlanarBuffer,
              let uploadedSource = uploadPlanarBuffer(planarBuffer) else {
            return nil
        }
        let width = Int(sourceFrame.width) > 0 ? Int(sourceFrame.width) : fallbackWidth
        let height = Int(sourceFrame.height) > 0 ? Int(sourceFrame.height) : fallbackHeight
        guard width > 0, height > 0 else { return nil }

        return ResolvedFrame(
            frame: frame,
            source: uploadedSource,
            colorUniforms: uniforms,
            cropWidth: width,
            cropHeight: height,
            uvMin: SIMD2<Float>(0, 0),
            uvMax: SIMD2<Float>(1, 1)
        )
    }

    private func makeZeroCopySource(
        pixelBuffer: CVPixelBuffer,
        format: OSType,
        width: Int,
        height: Int
    ) -> PixelSource? {
        guard let cache = textureCache, CVPixelBufferGetIOSurface(pixelBuffer) != nil else { return nil }

        flushTextureCacheIfNeeded(width: width, height: height, format: format, cache: cache)

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            let chromaW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let chromaH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            guard chromaW > 0, chromaH > 0,
                  let yCVTex = createCVMetalTexture(cache: cache, pixelBuffer: pixelBuffer, format: .r8Unorm, width: width, height: height, planeIndex: 0),
                  let uvCVTex = createCVMetalTexture(cache: cache, pixelBuffer: pixelBuffer, format: .rg8Unorm, width: chromaW, height: chromaH, planeIndex: 1),
                  let yTex = CVMetalTextureGetTexture(yCVTex),
                  let uvTex = CVMetalTextureGetTexture(uvCVTex) else {
                return nil
            }
            zeroCopyFrameCount += 1
            return .biPlanar(y: yTex, uv: uvTex, backing: .mapped([yCVTex, uvCVTex]))

        case kCVPixelFormatType_32BGRA:
            guard let bgraCVTex = createCVMetalTexture(cache: cache, pixelBuffer: pixelBuffer, format: .bgra8Unorm, width: width, height: height, planeIndex: 0),
                  let bgraTex = CVMetalTextureGetTexture(bgraCVTex) else {
                return nil
            }
            zeroCopyFrameCount += 1
            return .bgra(texture: bgraTex, backing: .mapped([bgraCVTex]))

        default:
            return nil
        }
    }

    private func createCVMetalTexture(
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        format: MTLPixelFormat,
        width: Int,
        height: Int,
        planeIndex: Int
    ) -> CVMetalTexture? {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            format,
            width,
            height,
            planeIndex,
            &cvTexture
        )
        guard status == kCVReturnSuccess else { return nil }
        return cvTexture
    }

    private func flushTextureCacheIfNeeded(
        width: Int,
        height: Int,
        format: OSType,
        cache: CVMetalTextureCache
    ) {
        if width != lastCachedWidth || height != lastCachedHeight || format != lastCachedFormat {
            CVMetalTextureCacheFlush(cache, 0)
            lastCachedWidth = width
            lastCachedHeight = height
            lastCachedFormat = format
        }
    }

    private func nextUploadSlot() -> UploadSlot {
        uploadIndex = (uploadIndex + 1) % uploadRing.count
        // A slow GPU can still be sampling this slot when the ring wraps.
        if !isKnownUniquelyReferenced(&uploadRing[uploadIndex]) {
            uploadRing[uploadIndex] = UploadSlot()
        }
        return uploadRing[uploadIndex]
    }

    // Keep the original pixels for Metal's crop, scaling and color conversion even
    // when Core Video can't map the buffer directly into GPU textures.
    private func uploadPixelBuffer(_ buffer: CVPixelBuffer, format: OSType) -> PixelSource? {
        guard let device, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let slot = nextUploadSlot()
        switch format {
        case kCVPixelFormatType_32BGRA:
            guard let texture = slot.copyPlane(0, device: device, format: .bgra8Unorm,
                                               width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                               bytes: CVPixelBufferGetBaseAddress(buffer), stride: CVPixelBufferGetBytesPerRow(buffer))
            else { return nil }
            return .bgra(texture: texture, backing: .uploaded(slot))
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            func copyPlane(_ i: Int, _ format: MTLPixelFormat) -> MTLTexture? {
                slot.copyPlane(i, device: device, format: format,
                               width: CVPixelBufferGetWidthOfPlane(buffer, i), height: CVPixelBufferGetHeightOfPlane(buffer, i),
                               bytes: CVPixelBufferGetBaseAddressOfPlane(buffer, i), stride: CVPixelBufferGetBytesPerRowOfPlane(buffer, i))
            }
            guard let y = copyPlane(0, .r8Unorm), let uv = copyPlane(1, .rg8Unorm) else { return nil }
            return .biPlanar(y: y, uv: uv, backing: .uploaded(slot))
        default:
            return nil
        }
    }

    private func uploadPlanarBuffer(_ buffer: RTCYUVPlanarBuffer) -> PixelSource? {
        guard let device else { return nil }
        let width = Int(buffer.width)
        let height = Int(buffer.height)
        let chromaW = Int(buffer.chromaWidth)
        let chromaH = Int(buffer.chromaHeight)
        let slot = nextUploadSlot()
        guard let y = slot.copyPlane(0, device: device, format: .r8Unorm, width: width, height: height,
                                     bytes: buffer.dataY, stride: Int(buffer.strideY)),
              let u = slot.copyPlane(1, device: device, format: .r8Unorm, width: chromaW, height: chromaH,
                                     bytes: buffer.dataU, stride: Int(buffer.strideU)),
              let v = slot.copyPlane(2, device: device, format: .r8Unorm, width: chromaW, height: chromaH,
                                     bytes: buffer.dataV, stride: Int(buffer.strideV)) else { return nil }
        i420UploadCount += 1
        return .triPlanar(y: y, u: u, v: v, backing: .uploaded(slot))
    }

    nonisolated static func rotatedDisplaySize(width: Int, height: Int, rotation: RTCVideoRotation) -> CGSize {
        switch rotation {
        case ._90, ._270:
            return CGSize(width: height, height: width)
        case ._0, ._180:
            return CGSize(width: width, height: height)
        @unknown default:
            return CGSize(width: width, height: height)
        }
    }

    private static func ycbcrMatrixAttachment(from pixelBuffer: CVPixelBuffer) -> CFString? {
        guard let value = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil),
              CFGetTypeID(value) == CFStringGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: CFString.self)
    }

    private static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        fragmentName: String
    ) -> MTLRenderPipelineState? {
        guard let vertexFunction = library.makeFunction(name: "videoVertexShader"),
              let fragmentFunction = library.makeFunction(name: fragmentName) else {
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }
}
