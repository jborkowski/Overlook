import AudioToolbox
import Foundation
import OverlookCodeVAD
import OverlookDevice
import Synchronization

public struct SpeechActivitySnapshot: Equatable, Sendable {
    public let probability: Float
    public let isSpeech: Bool

    public init(probability: Float, isSpeech: Bool) {
        self.probability = probability
        self.isSpeech = isSpeech
    }
}

public protocol AudioCaptureProcessor: AnyObject, Sendable {
    var reportedLatencyMs: Double { get }
    var isBypassed: Bool { get }
    func reset()
    func releaseResources()
    @discardableResult func process(inPlace samples: UnsafeMutablePointer<Float>, count: Int) -> OSStatus
    var latestSpeechActivity: SpeechActivitySnapshot? { get }
}

public extension AudioCaptureProcessor {
    var latestSpeechActivity: SpeechActivitySnapshot? { nil }
}

extension AUSoundIsolationProcessor: AudioCaptureProcessor {}

/// Zero-allocation 48 kHz side-chain speech-activity detector (and optional zero-delay soft gate)
/// backed by the isolated pure-C99 `OverlookCodeVAD` engine.
public final class CodeVADSideChainProcessor: AudioCaptureProcessor, @unchecked Sendable {
    public static let supportedSampleRate: Double = 48_000
    public static let frameSize48k: Int = 480
    public static let frameSize16k: Int = Int(CODE_VAD_FRAME_SAMPLES)
    public static let defaultThreshold: Float = 0.5
    public static let defaultHangoverFrames: Int = 15 // 150 ms at 10 ms/frame
    public static let defaultAttackMs: Double = 10.0
    public static let defaultReleaseMs: Double = 40.0
    public static let defaultFloorGain: Float = 0.01 // -40 dB

    // Valid probabilities are in [0, 1] so bit 31 is always 0 and stores `isSpeech`.
    private static let noActivitySentinel: UInt32 = 0xFFFF_FFFF
    private static let speechBitMask: UInt32 = 0x8000_0000
    private static let probabilityBitMask: UInt32 = 0x7FFF_FFFF

    public let sampleRate: Double
    public let gateEnabled: Bool
    public let threshold: Float
    public let hangoverFrames: Int
    public let floorGain: Float
    public let reportedLatencyMs: Double = 0
    public private(set) var isBypassed: Bool

    private let attackCoeff: Float
    private let releaseCoeff: Float
    private var vadMemory: UnsafeMutableRawPointer?
    private var vad: OpaquePointer?
    private let accumulator48k: UnsafeMutablePointer<Float>
    private let frame16k: UnsafeMutablePointer<Int16>
    private var accumulatedCount: Int = 0
    private var hangoverRemaining: Int = 0
    private var gateOpen: Bool = false
    private var currentGain: Float
    private let latestActivityBits = Atomic<UInt32>(CodeVADSideChainProcessor.noActivitySentinel)

    public init(
        sampleRate: Double = CodeVADSideChainProcessor.supportedSampleRate,
        gateEnabled: Bool = false,
        threshold: Float = CodeVADSideChainProcessor.defaultThreshold,
        hangoverFrames: Int = CodeVADSideChainProcessor.defaultHangoverFrames,
        attackMs: Double = CodeVADSideChainProcessor.defaultAttackMs,
        releaseMs: Double = CodeVADSideChainProcessor.defaultReleaseMs,
        floorGain: Float = CodeVADSideChainProcessor.defaultFloorGain
    ) {
        self.sampleRate = sampleRate
        self.gateEnabled = gateEnabled
        self.threshold = threshold
        self.hangoverFrames = max(0, hangoverFrames)
        self.floorGain = min(1.0, max(0.0, floorGain))
        self.currentGain = gateEnabled ? self.floorGain : 1.0

        let effectiveRate = max(1.0, sampleRate)
        self.attackCoeff = Float(1.0 - exp(-1.0 / max(1.0, effectiveRate * max(0.1, attackMs) * 0.001)))
        self.releaseCoeff = Float(1.0 - exp(-1.0 / max(1.0, effectiveRate * max(0.1, releaseMs) * 0.001)))

        self.accumulator48k = UnsafeMutablePointer<Float>.allocate(capacity: Self.frameSize48k)
        self.accumulator48k.initialize(repeating: 0, count: Self.frameSize48k)
        self.frame16k = UnsafeMutablePointer<Int16>.allocate(capacity: Self.frameSize16k)
        self.frame16k.initialize(repeating: 0, count: Self.frameSize16k)

        guard abs(sampleRate - Self.supportedSampleRate) <= 1.0 else {
            self.isBypassed = true
            return
        }

        let stateSize = Int(code_vad_state_size())
        // Use at least 16-byte alignment so x86_64 `long double` alignment checks in `code_vad_init` succeed.
        let alignment = max(MemoryLayout<Double>.alignment, 16)
        let memory = UnsafeMutableRawPointer.allocate(byteCount: max(1, stateSize), alignment: alignment)
        if let initialized = code_vad_init(memory, stateSize) {
            self.vadMemory = memory
            self.vad = initialized
            self.isBypassed = false
        } else {
            memory.deallocate()
            self.isBypassed = true
        }
    }

    deinit {
        releaseResources()
        accumulator48k.deallocate()
        frame16k.deallocate()
    }

    public var latestSpeechActivity: SpeechActivitySnapshot? {
        let bits = latestActivityBits.load(ordering: .acquiring)
        guard bits != Self.noActivitySentinel else { return nil }
        let isSpeech = (bits & Self.speechBitMask) != 0
        let probability = Float(bitPattern: bits & Self.probabilityBitMask)
        return SpeechActivitySnapshot(probability: probability, isSpeech: isSpeech)
    }

    public func reset() {
        accumulatedCount = 0
        hangoverRemaining = 0
        gateOpen = false
        currentGain = gateEnabled ? floorGain : 1.0
        latestActivityBits.store(Self.noActivitySentinel, ordering: .releasing)
        if let vad {
            code_vad_reset(vad)
        }
    }

    public func releaseResources() {
        vad = nil
        if let memory = vadMemory {
            memory.deallocate()
            vadMemory = nil
        }
        accumulatedCount = 0
        hangoverRemaining = 0
        gateOpen = false
        currentGain = 1.0
        latestActivityBits.store(Self.noActivitySentinel, ordering: .releasing)
        isBypassed = true
    }

    @discardableResult
    public func process(inPlace samples: UnsafeMutablePointer<Float>, count: Int) -> OSStatus {
        guard count > 0, !isBypassed, let vad else { return noErr }

        var offset = 0
        while offset < count {
            let remainingInFrame = Self.frameSize48k - accumulatedCount
            let chunk = min(count - offset, remainingInFrame)
            accumulator48k.advanced(by: accumulatedCount).update(from: samples.advanced(by: offset), count: chunk)
            accumulatedCount += chunk

            if accumulatedCount == Self.frameSize48k {
                evaluateAccumulatedFrame(vad: vad)
                accumulatedCount = 0
            }

            if gateEnabled {
                let target = gateOpen ? Float(1.0) : floorGain
                let coeff = target > currentGain ? attackCoeff : releaseCoeff
                var gain = currentGain
                let end = offset + chunk
                for i in offset..<end {
                    gain += coeff * (target - gain)
                    samples[i] *= gain
                }
                currentGain = gain
            }

            offset += chunk
        }
        return noErr
    }

    private func evaluateAccumulatedFrame(vad: OpaquePointer) {
        // Zero-delay 3-tap boxcar decimation from 48 kHz mono Float32 to 16 kHz mono Int16.
        let oneThird: Float = 1.0 / 3.0
        for i in 0..<Self.frameSize16k {
            let base = i * 3
            let avg = (accumulator48k[base] + accumulator48k[base + 1] + accumulator48k[base + 2]) * oneThird
            let clamped = min(1.0, max(-1.0, avg))
            frame16k[i] = Int16((clamped * 32767.0).rounded())
        }

        var speechFlag: Int32 = 0
        let rawProbability = code_vad_push_frame(vad, frame16k, &speechFlag)
        let clamped = rawProbability.isFinite ? min(1.0, max(0.0, rawProbability)) : 0.0
        let probability: Float = clamped == 0.0 ? 0.0 : clamped
        let isSpeech = (speechFlag != 0) || (probability >= threshold)

        let packed = (probability.bitPattern & Self.probabilityBitMask) | (isSpeech ? Self.speechBitMask : 0)
        latestActivityBits.store(packed, ordering: .releasing)

        if gateEnabled {
            if isSpeech {
                gateOpen = true
                hangoverRemaining = hangoverFrames
            } else if hangoverRemaining > 0 {
                hangoverRemaining -= 1
                gateOpen = true
            } else {
                gateOpen = false
            }
        }
    }
}

/// Ordered chain of capture processors executed sequentially in place.
public final class CompositeCaptureProcessor: AudioCaptureProcessor, @unchecked Sendable {
    public let processors: [any AudioCaptureProcessor]

    public init(_ processors: [any AudioCaptureProcessor]) {
        self.processors = processors
    }

    public var reportedLatencyMs: Double {
        var total = 0.0
        for processor in processors where !processor.isBypassed {
            total += processor.reportedLatencyMs
        }
        return total
    }

    public var isBypassed: Bool {
        processors.allSatisfy(\.isBypassed)
    }

    public var latestSpeechActivity: SpeechActivitySnapshot? {
        for processor in processors.reversed() {
            if let snapshot = processor.latestSpeechActivity {
                return snapshot
            }
        }
        return nil
    }

    public func reset() {
        for processor in processors {
            processor.reset()
        }
    }

    public func releaseResources() {
        for processor in processors {
            processor.releaseResources()
        }
    }

    @discardableResult
    public func process(inPlace samples: UnsafeMutablePointer<Float>, count: Int) -> OSStatus {
        guard count > 0 else { return noErr }
        for processor in processors {
            let status = processor.process(inPlace: samples, count: count)
            if status != noErr {
                return status
            }
        }
        return noErr
    }
}

public enum AudioCapturePipelineFactory {
    public static func effectiveNoiseCancellationMode(
        _ mode: MicrophoneNoiseCancellationMode,
        flags: AudioFeatureFlags
    ) -> MicrophoneNoiseCancellationMode {
        flags.micNoiseCancellation ? mode : .off
    }

    public static func make(
        mode: MicrophoneNoiseCancellationMode,
        flags: AudioFeatureFlags,
        sampleRate: Double = AUSoundIsolationProcessor.supportedSampleRate
    ) -> (any AudioCaptureProcessor)? {
        guard abs(sampleRate - AUSoundIsolationProcessor.supportedSampleRate) <= 1.0 else {
            return nil
        }

        let effectiveMode = effectiveNoiseCancellationMode(mode, flags: flags)
        var chain: [any AudioCaptureProcessor] = []

        if let soundType = AUSoundIsolationProcessor.SoundType.from(mode: effectiveMode),
           let isolator = try? AUSoundIsolationProcessor(soundType: soundType, sampleRate: sampleRate) {
            chain.append(isolator)
        }

        if flags.codeVADActivityMonitor || flags.codeVADSilenceGate {
            let vad = CodeVADSideChainProcessor(sampleRate: sampleRate, gateEnabled: flags.codeVADSilenceGate)
            if !vad.isBypassed {
                chain.append(vad)
            }
        }

        switch chain.count {
        case 0:
            return nil
        case 1:
            return chain[0]
        default:
            return CompositeCaptureProcessor(chain)
        }
    }
}
