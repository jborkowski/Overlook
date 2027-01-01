import AppKit
import CoreVideo
import Foundation
import Metal
import MetalKit
@preconcurrency import WebRTC

@main
struct MetalVideoViewTests {
    private struct PixelBGRA: Equatable {
        let b: UInt8
        let g: UInt8
        let r: UInt8
        let a: UInt8
    }

    private enum ColorTag {
        case red, green, blue, white, black
    }

    @MainActor static func main() throws {
        checkMathAndUniformHelpers()

        guard let device = MTLCreateSystemDefaultDevice() else {
            print("MetalVideoView math/uniform tests passed (GPU unavailable; skipped render assertions).")
            return
        }

        let shaderURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Overlook/VideoShaders.metal")
        let shaderSource = try String(contentsOf: shaderURL, encoding: .utf8)
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        let commandQueue = device.makeCommandQueue()!

        let view = MetalVideoView(
            frame: NSRect(x: 0, y: 0, width: 64, height: 64),
            device: device,
            shaderLibrary: library
        )

        checkEventDrivenConfiguration(view)
        try checkNV12ColorSpacesAndRanges(view: view, device: device, queue: commandQueue)
        try checkBGRAZeroCopy(view: view, device: device, queue: commandQueue)
        try checkCropAndHalfTexelClamp(view: view, device: device, queue: commandQueue)
        try checkRotationsAndAspectFit(view: view, device: device, queue: commandQueue)
        try checkI420FallbackAndStaticDeduplication(view: view, device: device, queue: commandQueue)
        try checkPaddedOddI420AndNonIOSurfaceFallback(view: view, device: device, queue: commandQueue)
        try checkClearToBlack(view: view, device: device, queue: commandQueue)

        print("MetalVideoView passed config, zero-copy NV12/BGRA, BT.709/BT.601/video-range, crop clamp, rotation, I420 dedup and clear.")
    }

    // MARK: - Pure Math & Uniforms

    @MainActor
    private static func checkMathAndUniformHelpers() {
        let exact = MetalVideoView.aspectFitScale(
            drawableSize: CGSize(width: 1920, height: 1080),
            videoSize: CGSize(width: 1280, height: 720)
        )
        assertClose(exact.x, 1.0)
        assertClose(exact.y, 1.0)

        let letterbox = MetalVideoView.aspectFitScale(
            drawableSize: CGSize(width: 1000, height: 1000),
            videoSize: CGSize(width: 1920, height: 1080)
        )
        assertClose(letterbox.x, 1.0)
        assertClose(letterbox.y, 1080.0 / 1920.0)

        let pillarbox = MetalVideoView.aspectFitScale(
            drawableSize: CGSize(width: 1920, height: 1080),
            videoSize: CGSize(width: 1080, height: 1920)
        )
        assertClose(pillarbox.x, (1080.0 / 1920.0) / (1920.0 / 1080.0))
        assertClose(pillarbox.y, 1.0)

        let degenerate = MetalVideoView.aspectFitScale(
            drawableSize: .zero,
            videoSize: CGSize(width: 1920, height: 1080)
        )
        precondition(degenerate.x.isFinite && degenerate.y.isFinite)
        assertClose(degenerate.x, 1.0)
        assertClose(degenerate.y, 1.0)

        let u709Full = MetalVideoView.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            width: 1920,
            height: 1080
        )
        let u601Full = MetalVideoView.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
            width: 640,
            height: 480
        )
        let u2020Full = MetalVideoView.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
            width: 1920,
            height: 1080
        )
        let u709Video = MetalVideoView.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            width: 1920,
            height: 1080
        )
        let uDefaultHD = MetalVideoView.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: nil,
            width: 1280,
            height: 720
        )
        let uDefaultSD = MetalVideoView.colorUniforms(
            forPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: nil,
            width: 640,
            height: 480
        )

        precondition(!uniformsEqual(u709Full, u601Full))
        precondition(!uniformsEqual(u709Full, u2020Full))
        precondition(!uniformsEqual(u709Full, u709Video))
        precondition(uniformsEqual(uDefaultHD, u709Full))
        precondition(uniformsEqual(uDefaultSD, u601Full))
        assertClose(u709Full.offsets.x, 0.0)
        assertClose(u709Full.offsets.y, 128.0 / 255.0)
        assertClose(u709Video.offsets.x, 16.0 / 255.0)
        assertClose(u709Video.offsets.y, 128.0 / 255.0)
    }

    private static func uniformsEqual(_ lhs: ColorConversionUniforms, _ rhs: ColorConversionUniforms) -> Bool {
        lhs.matrix == rhs.matrix && lhs.offsets == rhs.offsets
    }

    private static func assertClose(_ actual: Float, _ expected: Float, tolerance: Float = 1e-4) {
        precondition(abs(actual - expected) <= tolerance, "Expected \(expected), got \(actual)")
    }

    // MARK: - MTKView Configuration

    @MainActor
    private static func checkEventDrivenConfiguration(_ view: MetalVideoView) {
        precondition(view.isPaused)
        precondition(view.enableSetNeedsDisplay)
        precondition(view.autoResizeDrawable)
        precondition(view.layerContentsRedrawPolicy == .onSetNeedsDisplay)
        precondition(view.colorPixelFormat == .bgra8Unorm)
        precondition(view.framebufferOnly)
        precondition(view.delegate === view)
        precondition(
            view.clearColor.red == 0 &&
            view.clearColor.green == 0 &&
            view.clearColor.blue == 0 &&
            view.clearColor.alpha == 1
        )
    }

    // MARK: - Color Spaces & Zero-Copy NV12

    @MainActor
    private static func checkNV12ColorSpacesAndRanges(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        let initialI420 = view.i420UploadCount
        let initialZeroCopy = view.zeroCopyFrameCount

        // Saturated warm orange-red (Y=128, Cb=80, Cr=192) separates BT.709 and BT.601 cleanly.
        let pb709 = try makeSolidNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            y: 128,
            cb: 80,
            cr: 192
        )
        let frame709 = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb709), rotation: ._0, timeStampNs: 1)
        let pixels709 = try renderFrameToPixels(view: view, frame: frame709, width: 64, height: 64, device: device, queue: queue)
        let c709 = sample(pixels709, width: 64, x: 32, y: 32)
        precondition(view.zeroCopyFrameCount == initialZeroCopy + 1)
        precondition(view.i420UploadCount == initialI420)
        assertPixel(c709, expected: (r: 229, g: 107, b: 39, a: 255), tolerance: 5)

        let pb601 = try makeSolidNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
            y: 128,
            cb: 80,
            cr: 192
        )
        let frame601 = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb601), rotation: ._0, timeStampNs: 2)
        let pixels601 = try renderFrameToPixels(view: view, frame: frame601, width: 64, height: 64, device: device, queue: queue)
        let c601 = sample(pixels601, width: 64, x: 32, y: 32)
        precondition(view.zeroCopyFrameCount == initialZeroCopy + 2)
        precondition(view.i420UploadCount == initialI420)
        assertPixel(c601, expected: (r: 218, g: 99, b: 43, a: 255), tolerance: 5)
        precondition(Int(c709.r) > Int(c601.r) + 5)
        precondition(Int(c709.g) > Int(c601.g) + 3)

        // Video range ('420v') vs full range ('420f') black level (Y=16) and white level (Y=235).
        let pbVideoBlack = try makeSolidNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            y: 16,
            cb: 128,
            cr: 128
        )
        let cVideoBlack = sample(
            try renderFrameToPixels(
                view: view,
                frame: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pbVideoBlack), rotation: ._0, timeStampNs: 3),
                width: 64,
                height: 64,
                device: device,
                queue: queue
            ),
            width: 64,
            x: 32,
            y: 32
        )
        precondition(cVideoBlack.r <= 3 && cVideoBlack.g <= 3 && cVideoBlack.b <= 3)

        let pbFullDark = try makeSolidNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            y: 16,
            cb: 128,
            cr: 128
        )
        let cFullDark = sample(
            try renderFrameToPixels(
                view: view,
                frame: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pbFullDark), rotation: ._0, timeStampNs: 4),
                width: 64,
                height: 64,
                device: device,
                queue: queue
            ),
            width: 64,
            x: 32,
            y: 32
        )
        precondition(cFullDark.r >= 12 && cFullDark.r <= 21)

        let pbVideoWhite = try makeSolidNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            y: 235,
            cb: 128,
            cr: 128
        )
        let cVideoWhite = sample(
            try renderFrameToPixels(
                view: view,
                frame: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pbVideoWhite), rotation: ._0, timeStampNs: 5),
                width: 64,
                height: 64,
                device: device,
                queue: queue
            ),
            width: 64,
            x: 32,
            y: 32
        )
        precondition(cVideoWhite.r >= 252 && cVideoWhite.g >= 252 && cVideoWhite.b >= 252)

        let pbFullLight = try makeSolidNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            y: 235,
            cb: 128,
            cr: 128
        )
        let cFullLight = sample(
            try renderFrameToPixels(
                view: view,
                frame: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pbFullLight), rotation: ._0, timeStampNs: 6),
                width: 64,
                height: 64,
                device: device,
                queue: queue
            ),
            width: 64,
            x: 32,
            y: 32
        )
        precondition(cFullLight.r <= 240 && cFullLight.r >= 230)
    }

    // MARK: - Zero-Copy BGRA

    @MainActor
    private static func checkBGRAZeroCopy(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        let initialZeroCopy = view.zeroCopyFrameCount
        let initialI420 = view.i420UploadCount
        let pb = try makeBGRAPixelBuffer(width: 64, height: 64, b: 42, g: 180, r: 95, a: 255)
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb), rotation: ._0, timeStampNs: 7)
        let pixels = try renderFrameToPixels(view: view, frame: frame, width: 64, height: 64, device: device, queue: queue)
        let center = sample(pixels, width: 64, x: 32, y: 32)
        precondition(view.zeroCopyFrameCount == initialZeroCopy + 1)
        precondition(view.i420UploadCount == initialI420)
        assertPixel(center, expected: (r: 95, g: 180, b: 42, a: 255), tolerance: 2)
    }

    // MARK: - Sub-Rectangle Crop & Half-Texel Clamp

    @MainActor
    private static func checkCropAndHalfTexelClamp(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        // Green interior inside [8, 8, 32, 32], bright red padding outside to detect UV bleed.
        let pb = try makeNV12Buffer(
            width: 64,
            height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        ) { x, y in
            if x >= 8 && x < 40 && y >= 8 && y < 40 {
                return (180, 64, 64) // Green (R~79, G~222, B~61)
            }
            return (80, 100, 245) // Bright red padding (R~255, G~4, B~28)
        }

        let croppedBuffer = RTCCVPixelBuffer(
            pixelBuffer: pb,
            adaptedWidth: 32,
            adaptedHeight: 32,
            cropWidth: 32,
            cropHeight: 32,
            cropX: 8,
            cropY: 8
        )
        let frame = RTCVideoFrame(buffer: croppedBuffer, rotation: ._0, timeStampNs: 8)
        let pixels = try renderFrameToPixels(view: view, frame: frame, width: 32, height: 32, device: device, queue: queue)

        for y in 0..<32 {
            for x in 0..<32 {
                let p = sample(pixels, width: 32, x: x, y: y)
                precondition(p.r < 95 && p.g > 205, "Padding bled into cropped output at (\(x), \(y)): \(p)")
            }
        }
    }

    // MARK: - Rotations & Aspect-Fit Scaling

    @MainActor
    private static func checkRotationsAndAspectFit(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        // Asymmetric 32x16 quadrant frame: TL=red, TR=green, BL=blue, BR=white.
        let pb = try makeNV12Buffer(
            width: 32,
            height: 16,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ycbcrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        ) { x, y in
            switch (x < 16, y < 8) {
            case (true, true): return (82, 90, 240)   // Red
            case (false, true): return (172, 44, 21)  // Green
            case (true, false): return (41, 240, 110) // Blue
            case (false, false): return (235, 128, 128) // White
            }
        }

        let cases: [(RTCVideoRotation, ColorTag, ColorTag, ColorTag, ColorTag, (Int, Int))] = [
            // (rotation, TL, TR, BL, BR, letterbox/pillarbox black probe)
            (._0, .red, .green, .blue, .white, (32, 4)),
            (._90, .blue, .red, .white, .green, (4, 32)),
            (._180, .white, .blue, .green, .red, (32, 4)),
            (._270, .green, .white, .red, .blue, (4, 32)),
        ]

        for (rotation, tl, tr, bl, br, barProbe) in cases {
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb), rotation: rotation, timeStampNs: 9)
            let pixels = try renderFrameToPixels(view: view, frame: frame, width: 64, height: 64, device: device, queue: queue)

            assertTag(sample(pixels, width: 64, x: barProbe.0, y: barProbe.1), is: .black)

            if rotation == ._0 || rotation == ._180 {
                // 2:1 video in 64x64 -> active rows 16..<48
                assertTag(sample(pixels, width: 64, x: 16, y: 24), is: tl)
                assertTag(sample(pixels, width: 64, x: 48, y: 24), is: tr)
                assertTag(sample(pixels, width: 64, x: 16, y: 40), is: bl)
                assertTag(sample(pixels, width: 64, x: 48, y: 40), is: br)
            } else {
                // 1:2 video in 64x64 -> active cols 16..<48
                assertTag(sample(pixels, width: 64, x: 24, y: 16), is: tl)
                assertTag(sample(pixels, width: 64, x: 40, y: 16), is: tr)
                assertTag(sample(pixels, width: 64, x: 24, y: 48), is: bl)
                assertTag(sample(pixels, width: 64, x: 40, y: 48), is: br)
            }
        }
    }

    // MARK: - I420 Software Fallback & Static-Frame Deduplication

    @MainActor
    private static func checkI420FallbackAndStaticDeduplication(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        let buffer1 = makeSolidI420Buffer(width: 32, height: 32, y: 128, u: 80, v: 192)
        let frame1 = RTCVideoFrame(buffer: buffer1, rotation: ._0, timeStampNs: 10)
        let uploadsBefore = view.i420UploadCount
        let zeroCopyBefore = view.zeroCopyFrameCount

        let p1 = try renderFrameToPixels(view: view, frame: frame1, width: 32, height: 32, device: device, queue: queue)
        precondition(view.i420UploadCount == uploadsBefore + 1)
        precondition(view.zeroCopyFrameCount == zeroCopyBefore)
        assertTag(sample(p1, width: 32, x: 16, y: 16), is: .red)

        // Repeated renderToRenderPass calls (e.g. static screen during window resize) must not re-upload.
        for size in [48, 64, 32] {
            let drawsBefore = view.drawCallCount
            let resized = try renderCurrentStateToPixels(view: view, width: size, height: size, device: device, queue: queue)
            precondition(view.drawCallCount == drawsBefore + 1)
            precondition(view.i420UploadCount == uploadsBefore + 1)
            assertTag(sample(resized, width: size, x: size / 2, y: size / 2), is: .red)
        }

        // Submitting a second I420 frame increments upload count and updates output.
        let buffer2 = makeSolidI420Buffer(width: 32, height: 32, y: 172, u: 44, v: 21)
        let frame2 = RTCVideoFrame(buffer: buffer2, rotation: ._0, timeStampNs: 11)
        let p2 = try renderFrameToPixels(view: view, frame: frame2, width: 32, height: 32, device: device, queue: queue)
        precondition(view.i420UploadCount == uploadsBefore + 2)
        assertTag(sample(p2, width: 32, x: 16, y: 16), is: .green)
    }

    // MARK: - Padded Odd I420 & Non-IOSurface Fallback

    @MainActor
    private static func checkPaddedOddI420AndNonIOSurfaceFallback(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        let padded = RTCMutableI420Buffer(width: 641, height: 481, strideY: 704, strideU: 384, strideV: 384)
        padded.mutableDataY.initialize(repeating: 255, count: 704 * 481)
        padded.mutableDataU.initialize(repeating: 255, count: 384 * Int(padded.chromaHeight))
        padded.mutableDataV.initialize(repeating: 255, count: 384 * Int(padded.chromaHeight))
        for r in 0..<481 {
            padded.mutableDataY.advanced(by: r * 704).initialize(repeating: 172, count: 641)
        }
        for r in 0..<Int(padded.chromaHeight) {
            padded.mutableDataU.advanced(by: r * 384).initialize(repeating: 44, count: Int(padded.chromaWidth))
            padded.mutableDataV.advanced(by: r * 384).initialize(repeating: 21, count: Int(padded.chromaWidth))
        }
        let pOdd = try renderFrameToPixels(
            view: view,
            frame: RTCVideoFrame(buffer: padded, rotation: ._0, timeStampNs: 12),
            width: 641,
            height: 481,
            device: device,
            queue: queue
        )
        assertTag(sample(pOdd, width: 641, x: 640, y: 480), is: .green)

        // Non-IOSurface BGRA CVPixelBuffer falls back via RTCCVPixelBuffer.toI420() (BT.601 video range).
        for (value, expectedBlack) in [(UInt8(0), true), (UInt8(255), false)] {
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pb)
            precondition(status == kCVReturnSuccess && pb != nil)
            let bgra = pb!
            CVPixelBufferLockBaseAddress(bgra, [])
            let base = CVPixelBufferGetBaseAddress(bgra)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(bgra)
            for row in 0..<64 {
                for col in 0..<64 {
                    let o = row * stride + col * 4
                    base[o] = value
                    base[o + 1] = value
                    base[o + 2] = value
                    base[o + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(bgra, [])
            let pixels = try renderFrameToPixels(
                view: view,
                frame: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: bgra), rotation: ._0, timeStampNs: 13),
                width: 64,
                height: 64,
                device: device,
                queue: queue
            )
            let c = sample(pixels, width: 64, x: 32, y: 32)
            if expectedBlack {
                assertPixel(c, expected: (r: 0, g: 0, b: 0, a: 255), tolerance: 3)
            } else {
                assertPixel(c, expected: (r: 255, g: 255, b: 255, a: 255), tolerance: 3)
            }
        }
    }

    // MARK: - Clear to Black

    @MainActor
    private static func checkClearToBlack(
        view: MetalVideoView,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws {
        view.clear()
        let pixels = try renderCurrentStateToPixels(view: view, width: 32, height: 32, device: device, queue: queue)
        for (x, y) in [(0, 0), (16, 16), (31, 31)] {
            precondition(sample(pixels, width: 32, x: x, y: y) == PixelBGRA(b: 0, g: 0, r: 0, a: 255))
        }
    }

    // MARK: - Offscreen Render & Pixel Helpers

    @MainActor
    private static func renderFrameToPixels(
        view: MetalVideoView,
        frame: RTCVideoFrame,
        width: Int,
        height: Int,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws -> [UInt8] {
        view.renderFrame(frame)
        return try renderCurrentStateToPixels(view: view, width: width, height: height, device: device, queue: queue)
    }

    @MainActor
    private static func renderCurrentStateToPixels(
        view: MetalVideoView,
        width: Int,
        height: Int,
        device: MTLDevice,
        queue: MTLCommandQueue
    ) throws -> [UInt8] {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        let texture = device.makeTexture(descriptor: desc)!

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        let commandBuffer = queue.makeCommandBuffer()!
        let rendered = view.renderToRenderPass(
            descriptor: pass,
            targetSize: CGSize(width: width, height: height),
            commandBuffer: commandBuffer
        )
        precondition(rendered)

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        precondition(commandBuffer.status == .completed, "Command buffer failed: \(String(describing: commandBuffer.error))")

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(
            &bytes,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        return bytes
    }

    private static func sample(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> PixelBGRA {
        let offset = (y * width + x) * 4
        return PixelBGRA(b: bytes[offset], g: bytes[offset + 1], r: bytes[offset + 2], a: bytes[offset + 3])
    }

    private static func assertPixel(
        _ pixel: PixelBGRA,
        expected: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
        tolerance: Int
    ) {
        precondition(abs(Int(pixel.r) - Int(expected.r)) <= tolerance, "R mismatch: got \(pixel.r), expected \(expected.r)")
        precondition(abs(Int(pixel.g) - Int(expected.g)) <= tolerance, "G mismatch: got \(pixel.g), expected \(expected.g)")
        precondition(abs(Int(pixel.b) - Int(expected.b)) <= tolerance, "B mismatch: got \(pixel.b), expected \(expected.b)")
        precondition(abs(Int(pixel.a) - Int(expected.a)) <= tolerance, "A mismatch: got \(pixel.a), expected \(expected.a)")
    }

    private static func assertTag(_ pixel: PixelBGRA, is tag: ColorTag) {
        switch tag {
        case .red:
            precondition(pixel.r > 200 && pixel.g < 120 && pixel.b < 70, "Expected red, got \(pixel)")
        case .green:
            precondition(pixel.g > 180 && pixel.r < 90 && pixel.b < 70, "Expected green, got \(pixel)")
        case .blue:
            precondition(pixel.b > 200 && pixel.r < 70 && pixel.g < 70, "Expected blue, got \(pixel)")
        case .white:
            precondition(pixel.r > 225 && pixel.g > 225 && pixel.b > 225, "Expected white, got \(pixel)")
        case .black:
            precondition(pixel.r <= 2 && pixel.g <= 2 && pixel.b <= 2, "Expected black, got \(pixel)")
        }
    }

    // MARK: - Pixel Buffer Fixtures

    private static func makeSolidNV12Buffer(
        width: Int,
        height: Int,
        pixelFormat: OSType,
        ycbcrMatrix: CFString,
        y: UInt8,
        cb: UInt8,
        cr: UInt8
    ) throws -> CVPixelBuffer {
        try makeNV12Buffer(width: width, height: height, pixelFormat: pixelFormat, ycbcrMatrix: ycbcrMatrix) { _, _ in
            (y, cb, cr)
        }
    }

    private static func makeNV12Buffer(
        width: Int,
        height: Int,
        pixelFormat: OSType,
        ycbcrMatrix: CFString,
        pixel: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, attrs as CFDictionary, &pixelBuffer)
        precondition(status == kCVReturnSuccess && pixelBuffer != nil)
        let pb = pixelBuffer!
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, ycbcrMatrix, .shouldPropagate)

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

        for row in 0..<height {
            for col in 0..<width {
                let (yv, cb, cr) = pixel(col, row)
                yBase[row * yStride + col] = yv
                if row % 2 == 0 && col % 2 == 0 {
                    let uvOffset = (row / 2) * uvStride + col
                    uvBase[uvOffset] = cb
                    uvBase[uvOffset + 1] = cr
                }
            }
        }
        return pb
    }

    private static func makeBGRAPixelBuffer(
        width: Int,
        height: Int,
        b: UInt8,
        g: UInt8,
        r: UInt8,
        a: UInt8
    ) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        precondition(status == kCVReturnSuccess && pixelBuffer != nil)
        let pb = pixelBuffer!

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        for row in 0..<height {
            for col in 0..<width {
                let offset = row * stride + col * 4
                base[offset] = b
                base[offset + 1] = g
                base[offset + 2] = r
                base[offset + 3] = a
            }
        }
        return pb
    }

    private static func makeSolidI420Buffer(
        width: Int32,
        height: Int32,
        y: UInt8,
        u: UInt8,
        v: UInt8
    ) -> RTCMutableI420Buffer {
        let buffer = RTCMutableI420Buffer(width: width, height: height)
        for row in 0..<Int(height) {
            let rowPtr = buffer.mutableDataY.advanced(by: row * Int(buffer.strideY))
            rowPtr.initialize(repeating: y, count: Int(width))
        }
        for row in 0..<Int(buffer.chromaHeight) {
            let uPtr = buffer.mutableDataU.advanced(by: row * Int(buffer.strideU))
            let vPtr = buffer.mutableDataV.advanced(by: row * Int(buffer.strideV))
            uPtr.initialize(repeating: u, count: Int(buffer.chromaWidth))
            vPtr.initialize(repeating: v, count: Int(buffer.chromaWidth))
        }
        return buffer
    }
}
