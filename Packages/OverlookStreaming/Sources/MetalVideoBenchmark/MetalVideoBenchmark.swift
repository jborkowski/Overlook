#if os(macOS)
import AppKit
import MetalKit
import OverlookStreaming
@preconcurrency import WebRTC

/// Measures process CPU for offscreen rendering, excluding decode, networking and window presentation.
@main struct MetalVideoBenchmark {
    @MainActor static func main() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("A Metal device is required to benchmark video rendering.")
            return
        }
        let queue = device.makeCommandQueue()!
        let size = CGSize(width: 1920, height: 1080)
        let view = MetalVideoView(frame: NSRect(origin: .zero, size: size), device: device)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false
        )
        desc.usage = .renderTarget
        desc.storageMode = .private
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = device.makeTexture(descriptor: desc)!
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        for (label, format, surface, redraw) in [
            ("NV12", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true, false),
            ("NV12 redraw", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true, true),
            ("NV12 fallback", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, false, false),
            ("BGRA fallback", kCVPixelFormatType_32BGRA, false, false),
        ] {
            let frames = (0..<4).map { index in
                let attrs: [CFString: Any] = [
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                    kCVPixelBufferMetalCompatibilityKey: true,
                ]
                var pb: CVPixelBuffer?
                let status = CVPixelBufferCreate(nil, desc.width, desc.height, format, surface ? attrs as CFDictionary : nil, &pb)
                precondition(status == kCVReturnSuccess)
                return RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb!), rotation: ._0, timeStampNs: Int64(index))
            }
            var results = [Double]()
            let before = view.i420UploadCount
            let frameCount = 120
            for trial in 0...5 {
                let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                for i in 0..<frameCount {
                    autoreleasepool {
                        if !redraw || (i == 0 && trial == 0) { view.renderFrame(frames[i % frames.count]) }
                        let cb = queue.makeCommandBuffer()!
                        precondition(view.renderToRenderPass(descriptor: pass, targetSize: size, commandBuffer: cb))
                        cb.commit()
                        cb.waitUntilCompleted()
                        precondition(cb.status == .completed)
                    }
                }
                let end = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                if trial > 0 { results.append(Double(end - start) / Double(frameCount) / 1000) }
            }
            print(label, String(format: "%.1f CPU µs/frame", results.sorted()[results.count / 2]),
                  view.i420UploadCount - before, "I420 uploads")
        }
    }
}
#else
@main struct MetalVideoBenchmark {
    static func main() {}
}
#endif
