import Foundation
import Vision
import CoreImage
import AppKit
import Observation

@Observable
@MainActor
class OCRManager {
    var isProcessing = false
    var lastRecognizedText = ""
    var recognizedRegions: [TextRegion] = []

    @ObservationIgnored nonisolated private let ciContext = CIContext()
    @ObservationIgnored nonisolated(unsafe) private var textRecognitionRequest: VNRecognizeTextRequest?
    @ObservationIgnored nonisolated(unsafe) private var textObservationRequest: VNRecognizeTextRequest?
    @ObservationIgnored nonisolated private let ocrQueue = DispatchQueue(label: "com.overlook.ocr", qos: .userInitiated)

    init() {
        setupOCRRequests()
    }

    private func setupOCRRequests() {
        let recognitionRequest = VNRecognizeTextRequest()
        recognitionRequest.recognitionLevel = .accurate
        recognitionRequest.usesLanguageCorrection = true
        recognitionRequest.recognitionLanguages = ["en-US", "en-GB"]
        recognitionRequest.automaticallyDetectsLanguage = true
        textRecognitionRequest = recognitionRequest

        let observationRequest = VNRecognizeTextRequest()
        observationRequest.recognitionLevel = .fast
        observationRequest.usesLanguageCorrection = false
        observationRequest.recognitionLanguages = ["en-US", "en-GB"]
        observationRequest.automaticallyDetectsLanguage = true
        textObservationRequest = observationRequest
    }

    func recognizeText(at point: CGPoint, in pixelBuffer: CVPixelBuffer?) async throws -> String {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }
        let cropRect = createRegionOfInterest(around: point, in: pixelBuffer)
        return try await recognizeText(inCropRect: cropRect, pixelBuffer: pixelBuffer, requireNonEmpty: true)
    }

    func recognizeTextInRegion(_ region: CGRect, in pixelBuffer: CVPixelBuffer?) async throws -> String {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }
        let bufferSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let cropRect = CGRect(
            x: region.origin.x * bufferSize.width,
            y: region.origin.y * bufferSize.height,
            width: region.size.width * bufferSize.width,
            height: region.size.height * bufferSize.height
        )
        return try await recognizeText(inCropRect: cropRect, pixelBuffer: pixelBuffer, requireNonEmpty: false)
    }

    private func runOnOCRQueue<T: Sendable>(
        _ operation: @escaping @Sendable (OCRManager) -> Result<T, Error>
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ocrQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: OCRError.processingFailed)
                    return
                }
                continuation.resume(with: operation(self))
            }
        }
    }

    private func recognizeText(inCropRect cropRect: CGRect, pixelBuffer: CVPixelBuffer, requireNonEmpty: Bool) async throws -> String {
        isProcessing = true
        defer { isProcessing = false }

        let pixelBufferBox = PixelBufferBox(pixelBuffer)
        let recognizedText = try await runOnOCRQueue { manager in
            manager.performTextRecognition(inCropRect: cropRect, pixelBuffer: pixelBufferBox.pixelBuffer)
        }

        lastRecognizedText = recognizedText
        if requireNonEmpty && recognizedText.isEmpty {
            throw OCRError.noTextFound
        }
        return recognizedText
    }

    nonisolated private func performTextRecognition(inCropRect cropRect: CGRect, pixelBuffer: CVPixelBuffer) -> Result<String, Error> {
        guard let request = textRecognitionRequest else {
            return .failure(OCRError.requestNotInitialized)
        }

        let croppedBuffer = cropPixelBuffer(pixelBuffer, to: cropRect)
        let handler = VNImageRequestHandler(cvPixelBuffer: croppedBuffer, options: [:])

        do {
            try handler.perform([request])
            guard let observations = request.results else {
                return .failure(OCRError.noTextFound)
            }
            let recognizedText = observations.compactMap { observation in
                observation.topCandidates(1).first?.string
            }.joined(separator: " ")
            return .success(recognizedText)
        } catch {
            return .failure(error)
        }
    }

    func detectTextRegions(in pixelBuffer: CVPixelBuffer?) async throws -> [TextRegion] {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }

        let pixelBufferBox = PixelBufferBox(pixelBuffer)
        let textRegions = try await runOnOCRQueue { manager in
            manager.performTextDetection(in: pixelBufferBox.pixelBuffer)
        }

        recognizedRegions = textRegions
        return textRegions
    }

    nonisolated private func performTextDetection(in pixelBuffer: CVPixelBuffer) -> Result<[TextRegion], Error> {
        guard let request = textObservationRequest else {
            return .failure(OCRError.requestNotInitialized)
        }

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])

        do {
            try handler.perform([request])
            guard let observations = request.results else {
                return .success([])
            }
            let textRegions = observations.compactMap { observation -> TextRegion? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return TextRegion(
                    text: candidate.string,
                    boundingBox: observation.boundingBox,
                    confidence: candidate.confidence
                )
            }
            return .success(textRegions)
        } catch {
            return .failure(error)
        }
    }
    
    nonisolated private func createRegionOfInterest(around point: CGPoint, in pixelBuffer: CVPixelBuffer) -> CGRect {
        let bufferSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let clampedX = max(0, min(1, point.x))
        let clampedY = max(0, min(1, point.y))
        
        let minAxis = min(bufferSize.width, bufferSize.height)
        let regionSize: CGFloat = min(800, minAxis)

        let centerX = clampedX * bufferSize.width
        let centerY = clampedY * bufferSize.height

        let rawX = centerX - regionSize / 2
        let rawY = centerY - regionSize / 2

        let x = max(0, min(rawX, bufferSize.width - regionSize))
        let y = max(0, min(rawY, bufferSize.height - regionSize))

        let regionRect = CGRect(x: x, y: y, width: regionSize, height: regionSize)
        
        return regionRect
    }
    
    nonisolated private func cropPixelBuffer(_ pixelBuffer: CVPixelBuffer, to rect: CGRect) -> CVPixelBuffer {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let sourceExtent = ciImage.extent.integral
        let requested = rect.integral
        let clipped = requested.intersection(sourceExtent)

        if clipped.isEmpty {
            return pixelBuffer
        }

        let croppedImage = ciImage
            .cropped(to: clipped)
            .transformed(by: CGAffineTransform(translationX: -clipped.origin.x, y: -clipped.origin.y))
        
        var croppedPixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(clipped.width),
            Int(clipped.height),
            CVPixelBufferGetPixelFormatType(pixelBuffer),
            nil,
            &croppedPixelBuffer
        )
        
        guard status == kCVReturnSuccess, let outputBuffer = croppedPixelBuffer else {
            return pixelBuffer
        }
        
        ciContext.render(croppedImage, to: outputBuffer)
        
        return outputBuffer
    }
    
    // MARK: - Advanced OCR Features
    
    func copyTextToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
    
    func getTextAtLocation(_ point: CGPoint, in pixelBuffer: CVPixelBuffer?) async throws -> String {
        // First detect all text regions
        let regions = try await detectTextRegions(in: pixelBuffer)
        
        // Find the region that contains the click point
        for region in regions {
            if region.boundingBox.contains(point) {
                return region.text
            }
        }
        
        // If no region contains the point, perform OCR in a small area around the point
        let smallRegion = CGRect(
            x: max(0, point.x - 0.05),
            y: max(0, point.y - 0.05),
            width: min(0.1, 1.0),
            height: min(0.1, 1.0)
        )
        
        return try await recognizeTextInRegion(smallRegion, in: pixelBuffer)
    }
}

// MARK: - Supporting Types
struct TextRegion: Identifiable, Codable, Sendable {
    let id: UUID
    let text: String
    let boundingBox: CGRect
    let confidence: Float

    init(id: UUID = UUID(), text: String, boundingBox: CGRect, confidence: Float) {
        self.id = id
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }
    
    var displayText: String {
        return confidence > 0.5 ? text : "[\(text)]"
    }
}

private struct PixelBufferBox: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer

    init(_ pixelBuffer: CVPixelBuffer) {
        self.pixelBuffer = pixelBuffer
    }
}

enum OCRError: Error, LocalizedError {
    case noVideoFrame
    case requestNotInitialized
    case noTextFound
    case processingFailed
    
    var errorDescription: String? {
        switch self {
        case .noVideoFrame:
            return "No video frame available for OCR"
        case .requestNotInitialized:
            return "OCR request not properly initialized"
        case .noTextFound:
            return "No text found in the specified region"
        case .processingFailed:
            return "OCR processing failed"
        }
    }
}

// MARK: - OCR Configuration
extension OCRManager {
    func updateRecognitionLanguages(_ languages: [String]) {
        textRecognitionRequest?.recognitionLanguages = languages
        textObservationRequest?.recognitionLanguages = languages
    }
    
    func setRecognitionLevel(_ level: VNRequestTextRecognitionLevel) {
        textRecognitionRequest?.recognitionLevel = level
    }
    
    func enableLanguageCorrection(_ enabled: Bool) {
        textRecognitionRequest?.usesLanguageCorrection = enabled
    }
    
    func setMinimumTextHeight(_ height: Float) {
        textRecognitionRequest?.minimumTextHeight = height
        textObservationRequest?.minimumTextHeight = height
    }
}

// MARK: - Performance Optimization
extension OCRManager {
    func optimizeForRealTime() {
        textRecognitionRequest?.recognitionLevel = .fast
        textObservationRequest?.recognitionLevel = .fast
        textRecognitionRequest?.usesLanguageCorrection = false
        textObservationRequest?.usesLanguageCorrection = false
    }
    
    func optimizeForAccuracy() {
        textRecognitionRequest?.recognitionLevel = .accurate
        textObservationRequest?.recognitionLevel = .accurate
        textRecognitionRequest?.usesLanguageCorrection = true
        textObservationRequest?.usesLanguageCorrection = true
    }
}
