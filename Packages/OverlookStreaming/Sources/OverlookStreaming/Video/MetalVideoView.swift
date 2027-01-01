#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreMedia
import CoreVideo
@preconcurrency import MetalKit
import Synchronization
@preconcurrency import WebRTC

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
    private struct RenderState: @unchecked Sendable {
        var pendingFrame: RTCVideoFrame?
        var videoSize: CGSize = .zero
        var frameSequence: UInt64 = 0
        var displayScheduled = false
    }

    private struct PlanarTextureSet {
        var y: MTLTexture
        var u: MTLTexture
        var v: MTLTexture
        var width: Int
        var height: Int
        var chromaWidth: Int
        var chromaHeight: Int
    }

    private final class RetainedFrameResources: @unchecked Sendable {
        let frame: RTCVideoFrame
        let textures: [CVMetalTexture]

        init(frame: RTCVideoFrame, textures: [CVMetalTexture]) {
            self.frame = frame
            self.textures = textures
        }
    }

    private enum PixelSource {
        case biPlanar(y: MTLTexture, uv: MTLTexture, retained: [CVMetalTexture])
        case bgra(texture: MTLTexture, retained: [CVMetalTexture])
        case triPlanar(y: MTLTexture, u: MTLTexture, v: MTLTexture)
    }

    nonisolated private let renderState = Mutex(RenderState())

    private let commandQueue: MTLCommandQueue?
    private let nv12Pipeline: MTLRenderPipelineState?
    private let i420Pipeline: MTLRenderPipelineState?
    private let bgraPipeline: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private var currentFrame: RTCVideoFrame?
    private var currentFrameSequence: UInt64 = 0
    private var uploadedSequence: UInt64 = 0

    private var planarRing: [PlanarTextureSet?] = [nil, nil, nil]
    private var planarRingIndex = 0
    private var activePlanarSlotIndex: Int?

    private var lastCachedWidth = 0
    private var lastCachedHeight = 0
    private var lastCachedFormat: OSType = 0
    private var drawsSinceCacheFlush = 0

    public private(set) var drawCallCount = 0
    public private(set) var zeroCopyFrameCount = 0
    public private(set) var i420UploadCount = 0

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
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func resolveShaderLibrary(device: MTLDevice?, injected: MTLLibrary?) -> MTLLibrary? {
        if let injected {
            return injected
        }
        guard let device else { return nil }
        if let moduleLibrary = try? device.makeDefaultLibrary(bundle: .module) {
            return moduleLibrary
        }
        if let defaultLibrary = device.makeDefaultLibrary() {
            return defaultLibrary
        }
        if let shaderURL = Bundle.module.url(forResource: "VideoShaders", withExtension: "metal"),
           let source = try? String(contentsOf: shaderURL, encoding: .utf8) {
            return try? device.makeLibrary(source: source, options: nil)
        }
        return nil
    }

    nonisolated public func setSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        renderState.withLock { state in
            state.videoSize = size
        }
    }

    nonisolated public func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let shouldSchedule = renderState.withLock { state -> Bool in
            state.pendingFrame = frame
            state.frameSequence &+= 1
            guard !state.displayScheduled else { return false }
            state.displayScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.renderState.withLock { $0.displayScheduled = false }
                self.requestDisplay()
            }
        }
    }

    public func clear() {
        renderState.withLock { state in
            state.pendingFrame = nil
            state.videoSize = .zero
            state.frameSequence &+= 1
        }
        currentFrame = nil
        currentFrameSequence = 0
        uploadedSequence = 0
        activePlanarSlotIndex = nil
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

        let snapshot = renderState.withLock { state -> (frame: RTCVideoFrame?, sequence: UInt64) in
            if let pending = state.pendingFrame {
                state.pendingFrame = nil
                return (pending, state.frameSequence)
            }
            return (nil, state.frameSequence)
        }
        if let newFrame = snapshot.frame {
            currentFrame = newFrame
            currentFrameSequence = snapshot.sequence
        }

        guard let frame = currentFrame else {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                return false
            }
            encoder.endEncoding()
            return true
        }

        guard let resolved = resolveSourceAndUniforms(for: frame) else {
            return false
        }

        let displaySize = rotatedDisplaySize(width: resolved.cropWidth, height: resolved.cropHeight, rotation: frame.rotation)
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

        var retainedCVTextures: [CVMetalTexture] = []
        switch resolved.source {
        case let .biPlanar(y, uv, retained):
            var colorUniforms = resolved.colorUniforms
            encoder.setFragmentTexture(y, index: 0)
            encoder.setFragmentTexture(uv, index: 1)
            encoder.setFragmentBytes(&colorUniforms, length: MemoryLayout<ColorConversionUniforms>.stride, index: 1)
            retainedCVTextures = retained
        case let .triPlanar(y, u, v):
            var colorUniforms = resolved.colorUniforms
            encoder.setFragmentTexture(y, index: 0)
            encoder.setFragmentTexture(u, index: 1)
            encoder.setFragmentTexture(v, index: 2)
            encoder.setFragmentBytes(&colorUniforms, length: MemoryLayout<ColorConversionUniforms>.stride, index: 1)
        case let .bgra(texture, retained):
            encoder.setFragmentTexture(texture, index: 0)
            retainedCVTextures = retained
        }

        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        drawCallCount += 1

        let retained = RetainedFrameResources(frame: frame, textures: retainedCVTextures)
        commandBuffer.addCompletedHandler { _ in
            _ = retained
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

    private struct ResolvedFrame {
        var source: PixelSource
        var colorUniforms: ColorConversionUniforms
        var cropWidth: Int
        var cropHeight: Int
        var uvMin: SIMD2<Float>
        var uvMax: SIMD2<Float>
    }

    private func resolveSourceAndUniforms(for frame: RTCVideoFrame) -> ResolvedFrame? {
        if let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
            let pb = cvBuffer.pixelBuffer
            let format = CVPixelBufferGetPixelFormatType(pb)
            let bufW = CVPixelBufferGetWidth(pb)
            let bufH = CVPixelBufferGetHeight(pb)
            guard bufW > 0, bufH > 0 else { return nil }

            let hasValidCrop = cvBuffer.cropWidth > 0 && cvBuffer.cropHeight > 0
            let rawX = hasValidCrop ? Int(cvBuffer.cropX) : 0
            let rawY = hasValidCrop ? Int(cvBuffer.cropY) : 0
            let rawW = hasValidCrop ? Int(cvBuffer.cropWidth) : bufW
            let rawH = hasValidCrop ? Int(cvBuffer.cropHeight) : bufH
            let cropX = max(0, min(rawX, bufW - 1))
            let cropY = max(0, min(rawY, bufH - 1))
            let cropW = max(1, min(rawW, bufW - cropX))
            let cropH = max(1, min(rawH, bufH - cropY))

            let matrix = Self.ycbcrMatrixAttachment(from: pb)
            let uniforms = Self.colorUniforms(
                forPixelFormat: format, ycbcrMatrix: matrix, width: cropW, height: cropH
            )

            if let zeroCopy = makeZeroCopySource(pixelBuffer: pb, format: format, width: bufW, height: bufH) {
                let uvMin = SIMD2<Float>(Float(cropX) / Float(bufW), Float(cropY) / Float(bufH))
                let uvMax = SIMD2<Float>(Float(cropX + cropW) / Float(bufW), Float(cropY + cropH) / Float(bufH))
                return ResolvedFrame(
                    source: zeroCopy,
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
        if let cachedSource = reusePlanarSlotIfCurrent() {
            return ResolvedFrame(
                source: cachedSource,
                colorUniforms: uniforms,
                cropWidth: fallbackWidth,
                cropHeight: fallbackHeight,
                uvMin: SIMD2<Float>(0, 0),
                uvMax: SIMD2<Float>(1, 1)
            )
        }

        let sourceFrame = (frame.buffer is RTCYUVPlanarBuffer) ? frame : frame.newI420()
        guard let planarBuffer = sourceFrame.buffer as? RTCYUVPlanarBuffer,
              let uploadedSource = uploadPlanarBuffer(planarBuffer) else {
            return nil
        }
        let width = Int(sourceFrame.width) > 0 ? Int(sourceFrame.width) : fallbackWidth
        let height = Int(sourceFrame.height) > 0 ? Int(sourceFrame.height) : fallbackHeight
        guard width > 0, height > 0 else { return nil }

        return ResolvedFrame(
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
        guard let cache = textureCache else { return nil }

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
            return .biPlanar(y: yTex, uv: uvTex, retained: [yCVTex, uvCVTex])

        case kCVPixelFormatType_32BGRA:
            guard let bgraCVTex = createCVMetalTexture(cache: cache, pixelBuffer: pixelBuffer, format: .bgra8Unorm, width: width, height: height, planeIndex: 0),
                  let bgraTex = CVMetalTextureGetTexture(bgraCVTex) else {
                return nil
            }
            zeroCopyFrameCount += 1
            return .bgra(texture: bgraTex, retained: [bgraCVTex])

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
        drawsSinceCacheFlush += 1
        if width != lastCachedWidth || height != lastCachedHeight || format != lastCachedFormat || drawsSinceCacheFlush >= 60 {
            CVMetalTextureCacheFlush(cache, 0)
            lastCachedWidth = width
            lastCachedHeight = height
            lastCachedFormat = format
            drawsSinceCacheFlush = 0
        }
    }

    private func reusePlanarSlotIfCurrent() -> PixelSource? {
        guard uploadedSequence == currentFrameSequence,
              currentFrameSequence != 0,
              let slotIndex = activePlanarSlotIndex,
              let set = planarRing[slotIndex] else {
            return nil
        }
        return .triPlanar(y: set.y, u: set.u, v: set.v)
    }

    private func uploadPlanarBuffer(_ buffer: RTCYUVPlanarBuffer) -> PixelSource? {
        guard let device else { return nil }
        let width = Int(buffer.width)
        let height = Int(buffer.height)
        let chromaW = Int(buffer.chromaWidth)
        let chromaH = Int(buffer.chromaHeight)
        guard width > 0, height > 0, chromaW > 0, chromaH > 0 else { return nil }

        planarRingIndex = (planarRingIndex + 1) % planarRing.count
        let set: PlanarTextureSet
        if let existing = planarRing[planarRingIndex],
           existing.width == width,
           existing.height == height,
           existing.chromaWidth == chromaW,
           existing.chromaHeight == chromaH {
            set = existing
        } else {
            guard let yTex = Self.makeR8Texture(device: device, width: width, height: height),
                  let uTex = Self.makeR8Texture(device: device, width: chromaW, height: chromaH),
                  let vTex = Self.makeR8Texture(device: device, width: chromaW, height: chromaH) else {
                return nil
            }
            set = PlanarTextureSet(
                y: yTex, u: uTex, v: vTex,
                width: width, height: height,
                chromaWidth: chromaW, chromaHeight: chromaH
            )
            planarRing[planarRingIndex] = set
        }

        set.y.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: buffer.dataY,
            bytesPerRow: Int(buffer.strideY)
        )
        set.u.replace(
            region: MTLRegionMake2D(0, 0, chromaW, chromaH),
            mipmapLevel: 0,
            withBytes: buffer.dataU,
            bytesPerRow: Int(buffer.strideU)
        )
        set.v.replace(
            region: MTLRegionMake2D(0, 0, chromaW, chromaH),
            mipmapLevel: 0,
            withBytes: buffer.dataV,
            bytesPerRow: Int(buffer.strideV)
        )

        uploadedSequence = currentFrameSequence
        activePlanarSlotIndex = planarRingIndex
        i420UploadCount += 1
        return .triPlanar(y: set.y, u: set.u, v: set.v)
    }

    private func rotatedDisplaySize(width: Int, height: Int, rotation: RTCVideoRotation) -> CGSize {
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

    private static func makeR8Texture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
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
