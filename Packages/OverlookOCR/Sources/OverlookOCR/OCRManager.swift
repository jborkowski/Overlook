import Foundation
import Vision
import Observation

private final class OCRRequestCache: @unchecked Sendable {
    var recognition: VNRecognizeTextRequest?
    var observation: VNRecognizeTextRequest?
}

@Observable
@MainActor
public class OCRManager {
    public var isProcessing = false
    public var lastRecognizedText = ""
    public var recognizedRegions: [TextRegion] = []

    @ObservationIgnored nonisolated private let requestCache = OCRRequestCache()
    @ObservationIgnored nonisolated private let ocrQueue = DispatchQueue(label: "com.overlook.ocr", qos: .utility)

    public init() {}

    nonisolated private func configuredRequest(
        for keyPath: ReferenceWritableKeyPath<OCRRequestCache, VNRecognizeTextRequest?>,
        level: VNRequestTextRecognitionLevel,
        usesLanguageCorrection: Bool,
        automaticallyDetectsLanguage: Bool
    ) -> VNRecognizeTextRequest {
        if let existing = requestCache[keyPath: keyPath] {
            return existing
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = usesLanguageCorrection
        request.recognitionLanguages = ["en-US", "en-GB"]
        request.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        requestCache[keyPath: keyPath] = request
        return request
    }

    public func recognizeText(at point: CGPoint, in pixelBuffer: CVPixelBuffer?) async throws -> String {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }
        let normalizedROI = createNormalizedROI(around: point, in: pixelBuffer)
        return try await recognizeText(inNormalizedROI: normalizedROI, pixelBuffer: pixelBuffer, requireNonEmpty: true)
    }

    public func recognizeTextInRegion(_ region: CGRect, in pixelBuffer: CVPixelBuffer?) async throws -> String {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }
        return try await recognizeText(inNormalizedROI: region, pixelBuffer: pixelBuffer, requireNonEmpty: false)
    }

    private func runOnOCRQueue<T: Sendable>(
        qos: DispatchQoS = .utility,
        _ operation: @escaping @Sendable (OCRManager) -> Result<T, Error>
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ocrQueue.async(qos: qos) { [weak self] in
                guard let self else {
                    continuation.resume(throwing: OCRError.processingFailed)
                    return
                }
                continuation.resume(with: operation(self))
            }
        }
    }

    private func recognizeText(inNormalizedROI region: CGRect, pixelBuffer: CVPixelBuffer, requireNonEmpty: Bool) async throws -> String {
        isProcessing = true
        defer { isProcessing = false }

        let pixelBufferBox = PixelBufferBox(pixelBuffer)
        let recognizedText = try await runOnOCRQueue(qos: .userInitiated) { manager in
            manager.performTextRecognition(inNormalizedROI: region, pixelBuffer: pixelBufferBox.pixelBuffer)
        }

        lastRecognizedText = recognizedText
        if requireNonEmpty && recognizedText.isEmpty {
            throw OCRError.noTextFound
        }
        return recognizedText
    }

    nonisolated private func performTextRecognition(inNormalizedROI region: CGRect, pixelBuffer: CVPixelBuffer) -> Result<String, Error> {
        let request = configuredRequest(
            for: \.recognition,
            level: .accurate,
            usesLanguageCorrection: true,
            automaticallyDetectsLanguage: true
        )

        let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clipped = region.intersection(unitRect)
        request.regionOfInterest = clipped.isEmpty ? unitRect : clipped

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])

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

    public func detectTextRegions(in pixelBuffer: CVPixelBuffer?) async throws -> [TextRegion] {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }

        let pixelBufferBox = PixelBufferBox(pixelBuffer)
        let textRegions = try await runOnOCRQueue(qos: .utility) { manager in
            manager.performTextDetection(in: pixelBufferBox.pixelBuffer)
        }

        if !regionsMatch(recognizedRegions, textRegions) {
            recognizedRegions = textRegions
        }
        return recognizedRegions
    }

    private func regionsMatch(_ lhs: [TextRegion], _ rhs: [TextRegion]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { a, b in
            a.text == b.text &&
            a.confidence == b.confidence &&
            abs(a.boundingBox.origin.x - b.boundingBox.origin.x) < 0.001 &&
            abs(a.boundingBox.origin.y - b.boundingBox.origin.y) < 0.001 &&
            abs(a.boundingBox.size.width - b.boundingBox.size.width) < 0.001 &&
            abs(a.boundingBox.size.height - b.boundingBox.size.height) < 0.001
        }
    }

    nonisolated private func performTextDetection(in pixelBuffer: CVPixelBuffer) -> Result<[TextRegion], Error> {
        let request = configuredRequest(
            for: \.observation,
            level: .fast,
            usesLanguageCorrection: false,
            automaticallyDetectsLanguage: false
        )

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

    nonisolated private func createNormalizedROI(around point: CGPoint, in pixelBuffer: CVPixelBuffer) -> CGRect {
        let width = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let height = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        guard width > 0, height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        let minAxis = min(width, height)
        let regionSize = min(800, minAxis)
        let roiW = regionSize / width
        let roiH = regionSize / height

        let clampedX = max(0, min(1, point.x))
        let clampedY = max(0, min(1, point.y))
        let x = max(0, min(clampedX - roiW / 2, 1 - roiW))
        let y = max(0, min(clampedY - roiH / 2, 1 - roiH))

        return CGRect(x: x, y: y, width: roiW, height: roiH)
    }
}

// MARK: - Supporting Types
public struct TextRegion: Identifiable, Codable, Sendable {
    public let id: UUID
    public let text: String
    public let boundingBox: CGRect
    public let confidence: Float

    public init(id: UUID = UUID(), text: String, boundingBox: CGRect, confidence: Float) {
        self.id = id
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }
    
    public var displayText: String {
        return confidence > 0.5 ? text : "[\(text)]"
    }
}

private struct PixelBufferBox: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer

    init(_ pixelBuffer: CVPixelBuffer) {
        self.pixelBuffer = pixelBuffer
    }
}

public enum OCRError: Error, LocalizedError {
    case noVideoFrame
    case noTextFound
    case processingFailed
    
    public var errorDescription: String? {
        switch self {
        case .noVideoFrame:
            return "No video frame available for OCR"
        case .noTextFound:
            return "No text found in the specified region"
        case .processingFailed:
            return "OCR processing failed"
        }
    }
}
