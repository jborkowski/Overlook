import Foundation
import Vision
import AppKit
import Observation
import Synchronization

private struct OCRConfig: Sendable {
    var version: UInt64 = 0
    var recognitionLevel: VNRequestTextRecognitionLevel = .accurate
    var recognitionUsesLanguageCorrection = true
    var observationLevel: VNRequestTextRecognitionLevel = .fast
    var observationUsesLanguageCorrection = false
    var languages: [String] = ["en-US", "en-GB"]
    var minimumTextHeight: Float = 0
}

private final class OCRRequestCache: @unchecked Sendable {
    var recognition: VNRecognizeTextRequest?
    var recognitionVersion: UInt64 = .max
    var observation: VNRecognizeTextRequest?
    var observationVersion: UInt64 = .max
}

@Observable
@MainActor
class OCRManager {
    var isProcessing = false
    var lastRecognizedText = ""
    var recognizedRegions: [TextRegion] = []

    @ObservationIgnored nonisolated private let ocrConfig = Mutex(OCRConfig())
    @ObservationIgnored nonisolated private let requestCache = OCRRequestCache()
    @ObservationIgnored nonisolated private let ocrQueue = DispatchQueue(label: "com.overlook.ocr", qos: .utility)

    init() {}

    nonisolated private func configuredRequest(
        for keyPath: ReferenceWritableKeyPath<OCRRequestCache, VNRecognizeTextRequest?>,
        versionKeyPath: ReferenceWritableKeyPath<OCRRequestCache, UInt64>,
        level: KeyPath<OCRConfig, VNRequestTextRecognitionLevel>,
        languageCorrection: KeyPath<OCRConfig, Bool>,
        autoDetectLanguage: (OCRConfig) -> Bool
    ) -> VNRecognizeTextRequest {
        let config = ocrConfig.withLock { $0 }
        let request: VNRecognizeTextRequest
        let needsConfigure: Bool
        if let existing = requestCache[keyPath: keyPath] {
            request = existing
            needsConfigure = requestCache[keyPath: versionKeyPath] != config.version
        } else {
            request = VNRecognizeTextRequest()
            requestCache[keyPath: keyPath] = request
            needsConfigure = true
        }
        if needsConfigure {
            request.recognitionLevel = config[keyPath: level]
            request.usesLanguageCorrection = config[keyPath: languageCorrection]
            request.recognitionLanguages = config.languages
            request.automaticallyDetectsLanguage = autoDetectLanguage(config)
            request.minimumTextHeight = config.minimumTextHeight
            requestCache[keyPath: versionKeyPath] = config.version
        }
        return request
    }

    func recognizeText(at point: CGPoint, in pixelBuffer: CVPixelBuffer?) async throws -> String {
        guard let pixelBuffer else {
            throw OCRError.noVideoFrame
        }
        let normalizedROI = createNormalizedROI(around: point, in: pixelBuffer)
        return try await recognizeText(inNormalizedROI: normalizedROI, pixelBuffer: pixelBuffer, requireNonEmpty: true)
    }

    func recognizeTextInRegion(_ region: CGRect, in pixelBuffer: CVPixelBuffer?) async throws -> String {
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
            versionKeyPath: \.recognitionVersion,
            level: \.recognitionLevel,
            languageCorrection: \.recognitionUsesLanguageCorrection,
            autoDetectLanguage: { _ in true }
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

    func detectTextRegions(in pixelBuffer: CVPixelBuffer?) async throws -> [TextRegion] {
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
            versionKeyPath: \.observationVersion,
            level: \.observationLevel,
            languageCorrection: \.observationUsesLanguageCorrection,
            autoDetectLanguage: { $0.observationLevel != .fast || $0.languages.isEmpty }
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
    private func updateConfig(_ mutate: (inout OCRConfig) -> Void) {
        ocrConfig.withLock { config in
            mutate(&config)
            config.version &+= 1
        }
    }

    func updateRecognitionLanguages(_ languages: [String]) {
        updateConfig { $0.languages = languages }
    }

    func setRecognitionLevel(_ level: VNRequestTextRecognitionLevel) {
        updateConfig { $0.recognitionLevel = level }
    }

    func enableLanguageCorrection(_ enabled: Bool) {
        updateConfig { $0.recognitionUsesLanguageCorrection = enabled }
    }

    func setMinimumTextHeight(_ height: Float) {
        updateConfig { $0.minimumTextHeight = height }
    }
}

// MARK: - Performance Optimization
extension OCRManager {
    func optimizeForRealTime() {
        updateConfig {
            $0.recognitionLevel = .fast
            $0.observationLevel = .fast
            $0.recognitionUsesLanguageCorrection = false
            $0.observationUsesLanguageCorrection = false
        }
    }

    func optimizeForAccuracy() {
        updateConfig {
            $0.recognitionLevel = .accurate
            $0.observationLevel = .accurate
            $0.recognitionUsesLanguageCorrection = true
            $0.observationUsesLanguageCorrection = true
        }
    }
}
