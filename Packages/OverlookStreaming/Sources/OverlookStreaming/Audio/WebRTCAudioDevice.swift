#if os(macOS) && canImport(WebRTC)
import Foundation
import AudioUnit
import CoreAudio
import Darwin
import OverlookDevice
import Synchronization
import OverlookWebRTCBridge
@preconcurrency import WebRTC

private final class CaptureProcessingWorker: @unchecked Sendable {
    static let chunkFrames: Int = 480
    private static let ringCapacityFrames: UInt32 = 16_384
    private static let int16ToFloatScale: Float = 1.0 / 32768.0
    private static let floatToInt16Scale: Float = 32767.0

    private let context: OpaquePointer
    private let processor: any AudioCaptureProcessor
    private let stopRequested = Atomic<Bool>(false)
    private var thread: pthread_t?

    init(context: OpaquePointer, processor: any AudioCaptureProcessor) {
        self.context = context
        self.processor = processor
    }

    @discardableResult
    func start() -> Bool {
        guard thread == nil else { return true }
        stopRequested.store(false, ordering: .releasing)
        OverlookSetCaptureRingEnabled(context, true, Self.ringCapacityFrames)

        var attr = pthread_attr_t()
        pthread_attr_init(&attr)
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0)
        let retained = Unmanaged.passRetained(self).toOpaque()
        var createdThread: pthread_t?
        let status = pthread_create(&createdThread, &attr, { rawSelf in
            let worker = Unmanaged<CaptureProcessingWorker>.fromOpaque(rawSelf).takeRetainedValue()
            worker.runLoop()
            return nil
        }, retained)
        pthread_attr_destroy(&attr)
        if status == 0 {
            thread = createdThread
            return true
        } else {
            Unmanaged<CaptureProcessingWorker>.fromOpaque(retained).release()
            OverlookSetCaptureRingEnabled(context, false, 0)
            return false
        }
    }

    func stop() {
        OverlookSetCaptureRingEnabled(context, false, 0)
        stopRequested.store(true, ordering: .releasing)
        OverlookCaptureRingWake(context)
        if let createdThread = thread {
            pthread_join(createdThread, nil)
            thread = nil
        }
    }

    private func runLoop() {
        let frames = Self.chunkFrames
        let pcmBuffer = UnsafeMutablePointer<Int16>.allocate(capacity: frames)
        let floatBuffer = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let abl = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
        defer {
            pcmBuffer.deallocate()
            floatBuffer.deallocate()
            abl.deallocate()
        }

        abl.pointee.mNumberBuffers = 1
        abl.pointee.mBuffers = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(frames * MemoryLayout<Int16>.size),
            mData: UnsafeMutableRawPointer(pcmBuffer)
        )

        var sampleTime: Float64 = 0
        let frameCountU32 = UInt32(frames)
        let waitTimeoutNs: UInt64 = 50_000_000

        while !stopRequested.load(ordering: .acquiring) {
            let seq = OverlookCaptureRingSignalSeq(context)
            var processedAny = false
            while !stopRequested.load(ordering: .acquiring) {
                let popped = OverlookCaptureRingPop(context, pcmBuffer, frameCountU32)
                guard popped == frameCountU32 else { break }
                processedAny = true

                autoreleasepool {
                    for i in 0..<frames {
                        floatBuffer[i] = Float(pcmBuffer[i]) * Self.int16ToFloatScale
                    }

                    _ = processor.process(inPlace: floatBuffer, count: frames)

                    for i in 0..<frames {
                        let clamped = min(1.0, max(-1.0, floatBuffer[i]))
                        pcmBuffer[i] = Int16((clamped * Self.floatToInt16Scale).rounded())
                    }

                    var flags: AudioUnitRenderActionFlags = []
                    var timestamp = AudioTimeStamp()
                    timestamp.mSampleTime = sampleTime
                    timestamp.mHostTime = mach_absolute_time()
                    timestamp.mFlags = [.sampleTimeValid, .hostTimeValid]
                    sampleTime += Float64(frames)

                    _ = OverlookDeliverRecordedData(context, &flags, &timestamp, 1, frameCountU32, abl)
                }
            }

            if !processedAny && !stopRequested.load(ordering: .acquiring) {
                OverlookCaptureRingWait(context, seq, waitTimeoutNs)
            }
        }
    }
}

private final class SendableResultBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) {
        self.value = value
    }
}

private struct AudioDeviceState: @unchecked Sendable {
    var delegate: RTCAudioDeviceDelegate?
    var admThread: pthread_t?

    var inputDeviceUID: String?
    var outputDeviceUID: String?
    var noiseCancellationMode: MicrophoneNoiseCancellationMode = .off
    var featureFlags: AudioFeatureFlags = AudioFeatureFlags()
    var activeMicProcessingLatencyMs: Double?

    var isInitialized: Bool = false
    var isPlayoutInitialized: Bool = false
    var isRecordingInitialized: Bool = false
    var isPlaying: Bool = false
    var isRecording: Bool = false

    var wantsPlayoutInitialized: Bool = false
    var wantsPlaying: Bool = false
    var wantsRecordingInitialized: Bool = false
    var wantsRecording: Bool = false

    var inputSampleRate: Double = 48_000
    var outputSampleRate: Double = 48_000
    var inputIOBufferDuration: TimeInterval = 0.005
    var outputIOBufferDuration: TimeInterval = 0.005
    var inputChannels: Int = 1
    var outputChannels: Int = 2
    var inputLatency: TimeInterval = 0
    var outputLatency: TimeInterval = 0

    var activeInputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    var activeOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    var activeInputBufferFrames: UInt32 = 0
    var activeOutputBufferFrames: UInt32 = 0
}

public final class WebRTCAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    private let stateLock = Mutex(AudioDeviceState())
    private let callbackContext: OpaquePointer?

    private var inputUnit: AudioComponentInstance?
    private var outputUnit: AudioComponentInstance?

    private var inputBufferList: UnsafeMutablePointer<AudioBufferList>?
    private var inputBufferData: UnsafeMutableRawPointer?
    private var inputBufferCapacityFrames: UInt32 = 0
    private var captureProcessor: (any AudioCaptureProcessor)?
    private let activeProcessorRef = Mutex<(any AudioCaptureProcessor)?>(nil)
    private var captureWorker: CaptureProcessingWorker?
    public var onTelemetryChanged: (@Sendable () -> Void)?

    public init(
        inputDeviceUID: String?,
        outputDeviceUID: String?,
        noiseCancellationMode: MicrophoneNoiseCancellationMode = .off,
        featureFlags: AudioFeatureFlags = AudioFeatureFlags()
    ) {
        self.callbackContext = OverlookCreateAudioCallbackContext()
        super.init()
        let normalizedInput = inputDeviceUID?.isEmpty == true ? nil : inputDeviceUID
        let normalizedOutput = outputDeviceUID?.isEmpty == true ? nil : outputDeviceUID
        let normalizedFlags = AudioFeatureFlags(
            micNoiseCancellation: featureFlags.micNoiseCancellation,
            codeVADActivityMonitor: featureFlags.codeVADActivityMonitor,
            codeVADSilenceGate: featureFlags.codeVADSilenceGate
        )
        stateLock.withLock { state in
            state.inputDeviceUID = normalizedInput
            state.outputDeviceUID = normalizedOutput
            state.noiseCancellationMode = noiseCancellationMode
            state.featureFlags = normalizedFlags
        }
    }

    deinit {
        if let unit = outputUnit {
            _ = AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            outputUnit = nil
        }
        if let unit = inputUnit {
            _ = AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            inputUnit = nil
        }
        captureWorker?.stop()
        captureWorker = nil
        activeProcessorRef.withLock { $0 = nil }
        captureProcessor?.releaseResources()
        captureProcessor = nil
        if let ctx = callbackContext {
            OverlookDestroyAudioCallbackContext(ctx)
        }
        inputBufferList?.deallocate()
        inputBufferList = nil
        inputBufferData?.deallocate()
        inputBufferData = nil
    }

    // MARK: - Thread-safe Telemetry Accessors

    public var currentInputLatencySeconds: TimeInterval {
        stateLock.withLock { $0.inputLatency }
    }

    public var currentOutputLatencySeconds: TimeInterval {
        stateLock.withLock { $0.outputLatency }
    }

    public var currentIOBufferDurationSeconds: TimeInterval {
        stateLock.withLock { state in
            if state.isPlayoutInitialized { return state.outputIOBufferDuration }
            if state.isRecordingInitialized { return state.inputIOBufferDuration }
            return min(state.inputIOBufferDuration, state.outputIOBufferDuration)
        }
    }

    public var currentSampleRate: Double {
        stateLock.withLock { state in
            if state.isPlayoutInitialized { return state.outputSampleRate }
            if state.isRecordingInitialized { return state.inputSampleRate }
            return state.outputSampleRate
        }
    }

    public var currentInputSampleRate: Double {
        stateLock.withLock { $0.inputSampleRate }
    }

    public var currentOutputSampleRate: Double {
        stateLock.withLock { $0.outputSampleRate }
    }

    public var currentInputIOBufferDurationSeconds: TimeInterval {
        stateLock.withLock { $0.inputIOBufferDuration }
    }

    public var currentOutputIOBufferDurationSeconds: TimeInterval {
        stateLock.withLock { $0.outputIOBufferDuration }
    }

    public var activeInputDeviceID: AudioDeviceID {
        stateLock.withLock { $0.activeInputDeviceID }
    }

    public var activeOutputDeviceID: AudioDeviceID {
        stateLock.withLock { $0.activeOutputDeviceID }
    }

    public var activeMicProcessingLatencyMs: Double? {
        stateLock.withLock { $0.activeMicProcessingLatencyMs }
    }

    public var activeSpeechActivity: SpeechActivitySnapshot? {
        activeProcessorRef.withLock { $0?.latestSpeechActivity }
    }

    public var noiseCancellationMode: MicrophoneNoiseCancellationMode {
        stateLock.withLock { $0.noiseCancellationMode }
    }

    public var featureFlags: AudioFeatureFlags {
        stateLock.withLock { $0.featureFlags }
    }

    // MARK: - RTCAudioDevice Properties

    public var deviceInputSampleRate: Double {
        stateLock.withLock { $0.inputSampleRate }
    }

    public var inputIOBufferDuration: TimeInterval {
        stateLock.withLock { $0.inputIOBufferDuration }
    }

    public var inputNumberOfChannels: Int {
        stateLock.withLock { $0.inputChannels }
    }

    public var inputLatency: TimeInterval {
        stateLock.withLock { $0.inputLatency }
    }

    public var deviceOutputSampleRate: Double {
        stateLock.withLock { $0.outputSampleRate }
    }

    public var outputIOBufferDuration: TimeInterval {
        stateLock.withLock { $0.outputIOBufferDuration }
    }

    public var outputNumberOfChannels: Int {
        stateLock.withLock { $0.outputChannels }
    }

    public var outputLatency: TimeInterval {
        stateLock.withLock { $0.outputLatency }
    }

    public var isInitialized: Bool {
        stateLock.withLock { $0.isInitialized }
    }

    public var isPlayoutInitialized: Bool {
        stateLock.withLock { $0.isPlayoutInitialized }
    }

    public var isPlaying: Bool {
        stateLock.withLock { $0.isPlaying }
    }

    public var isRecordingInitialized: Bool {
        stateLock.withLock { $0.isRecordingInitialized }
    }

    public var isRecording: Bool {
        stateLock.withLock { $0.isRecording }
    }

    // MARK: - RTCAudioDevice Lifecycle

    public func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        let currentThread = pthread_self()
        let preferredInRate = delegate.preferredInputSampleRate > 0 ? delegate.preferredInputSampleRate : 48_000
        let preferredOutRate = delegate.preferredOutputSampleRate > 0 ? delegate.preferredOutputSampleRate : 48_000
        let preferredInDur = delegate.preferredInputIOBufferDuration > 0 ? delegate.preferredInputIOBufferDuration : 0.005
        let preferredOutDur = delegate.preferredOutputIOBufferDuration > 0 ? delegate.preferredOutputIOBufferDuration : 0.005

        stateLock.withLock { state in
            state.delegate = delegate
            state.admThread = currentThread
            state.inputSampleRate = preferredInRate
            state.outputSampleRate = preferredOutRate
            state.inputIOBufferDuration = preferredInDur
            state.outputIOBufferDuration = preferredOutDur
            state.isInitialized = true
        }
        CoreAudioDevices.clearSystemPowerSavingHint()
        return true
    }

    public func terminateDevice() -> Bool {
        performOnADMThreadSync {
            self.terminateOnADMThread()
        }
        return true
    }

    public func initializePlayout() -> Bool {
        performOnADMThreadSync {
            self.initializePlayoutOnADMThread(notifyParametersChange: true)
        }
    }

    public func startPlayout() -> Bool {
        performOnADMThreadSync {
            self.startPlayoutOnADMThread()
        }
    }

    public func stopPlayout() -> Bool {
        performOnADMThreadSync {
            self.stateLock.withLock { $0.wantsPlaying = false }
            return self.stopPlayoutOnADMThread()
        }
    }

    public func initializeRecording() -> Bool {
        performOnADMThreadSync {
            self.initializeRecordingOnADMThread(notifyParametersChange: true)
        }
    }

    public func startRecording() -> Bool {
        performOnADMThreadSync {
            self.startRecordingOnADMThread()
        }
    }

    public func stopRecording() -> Bool {
        performOnADMThreadSync {
            self.stateLock.withLock { $0.wantsRecording = false }
            return self.stopRecordingOnADMThread()
        }
    }

    // MARK: - In-Place Hot-Swap & Recovery

    @discardableResult
    public func reconfigureDevices(inputUID: String?, outputUID: String?) -> Bool {
        let normalizedInput = inputUID?.isEmpty == true ? nil : inputUID
        let normalizedOutput = outputUID?.isEmpty == true ? nil : outputUID

        return performOnADMThreadSync {
            self.stateLock.withLock { state in
                state.inputDeviceUID = normalizedInput
                state.outputDeviceUID = normalizedOutput
            }
            guard self.isInitialized else { return true }
            return self.recreateUnitsInPlace(recreateOutput: true, recreateInput: true)
        }
    }

    public func setNoiseCancellationMode(_ mode: MicrophoneNoiseCancellationMode) {
        performOnADMThreadAsync {
            let previous = self.stateLock.withLock { state -> MicrophoneNoiseCancellationMode in
                let old = state.noiseCancellationMode
                state.noiseCancellationMode = mode
                return old
            }
            guard previous != mode else { return }
            self.reconfigureCaptureProcessorOnADMThread()
        }
    }

    public func setFeatureFlags(_ flags: AudioFeatureFlags) {
        let normalized = AudioFeatureFlags(
            micNoiseCancellation: flags.micNoiseCancellation,
            codeVADActivityMonitor: flags.codeVADActivityMonitor,
            codeVADSilenceGate: flags.codeVADSilenceGate
        )
        performOnADMThreadAsync {
            let previous = self.stateLock.withLock { state -> AudioFeatureFlags in
                let old = state.featureFlags
                state.featureFlags = normalized
                return old
            }
            guard previous != normalized else { return }
            self.reconfigureCaptureProcessorOnADMThread()
        }
    }

    public func handleCoreAudioServiceRestarted() {
        performOnADMThreadAsync {
            guard self.isInitialized else { return }
            CoreAudioDevices.clearSystemPowerSavingHint()
            _ = self.recreateUnitsInPlace(recreateOutput: true, recreateInput: true)
        }
    }

    public func handleDevicePropertyChanged(_ deviceID: AudioDeviceID) {
        performOnADMThreadAsync {
            guard self.isInitialized else { return }
            let snapshot = self.stateLock.withLock { $0 }
            let resolvedOut = self.resolveOutputDeviceID(uid: snapshot.outputDeviceUID)
            let resolvedIn = self.resolveInputDeviceID(uid: snapshot.inputDeviceUID)

            var needsOutput = false
            if snapshot.wantsPlayoutInitialized || snapshot.wantsPlaying ||
                snapshot.isPlayoutInitialized || snapshot.isPlaying {
                if snapshot.activeOutputDeviceID != resolvedOut {
                    needsOutput = true
                } else if resolvedOut != AudioDeviceID(kAudioObjectUnknown),
                          (deviceID == AudioDeviceID(kAudioObjectUnknown) || deviceID == snapshot.activeOutputDeviceID) {
                    needsOutput = self.didDeviceParametersChange(
                        deviceID: resolvedOut,
                        scope: kAudioDevicePropertyScopeOutput,
                        expectedSampleRate: snapshot.outputSampleRate,
                        expectedChannels: snapshot.outputChannels,
                        expectedBufferFrames: snapshot.activeOutputBufferFrames
                    )
                }
            }

            var needsInput = false
            if snapshot.wantsRecordingInitialized || snapshot.wantsRecording ||
                snapshot.isRecordingInitialized || snapshot.isRecording {
                if snapshot.activeInputDeviceID != resolvedIn {
                    needsInput = true
                } else if resolvedIn != AudioDeviceID(kAudioObjectUnknown),
                          (deviceID == AudioDeviceID(kAudioObjectUnknown) || deviceID == snapshot.activeInputDeviceID) {
                    needsInput = self.didDeviceParametersChange(
                        deviceID: resolvedIn,
                        scope: kAudioDevicePropertyScopeInput,
                        expectedSampleRate: snapshot.inputSampleRate,
                        expectedChannels: snapshot.inputChannels,
                        expectedBufferFrames: snapshot.activeInputBufferFrames
                    )
                }
            }

            guard needsOutput || needsInput else { return }
            _ = self.recreateUnitsInPlace(recreateOutput: needsOutput, recreateInput: needsInput)
        }
    }

    // MARK: - ADM Thread Serialization

    private func performOnADMThreadSync<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
        let (delegate, isOnADM) = stateLock.withLock { state -> (RTCAudioDeviceDelegate?, Bool) in
            let onADM = state.admThread.map { pthread_equal(pthread_self(), $0) != 0 } ?? false
            return (state.delegate, onADM)
        }

        if let delegate, !isOnADM {
            let box = SendableResultBox<T?>(nil)
            delegate.dispatchSync {
                box.value = body()
            }
            if let value = box.value {
                return value
            }
        }
        return body()
    }

    private func performOnADMThreadAsync(_ body: @escaping @Sendable () -> Void) {
        let delegate = stateLock.withLock { $0.delegate }
        if let delegate {
            delegate.dispatchAsync {
                body()
            }
        } else {
            body()
        }
    }

    // MARK: - ADM-Thread Implementations

    private func terminateOnADMThread() {
        _ = stopPlayoutOnADMThread()
        _ = stopRecordingOnADMThread()

        disposeOutputUnit()
        disposeInputUnit()

        if let ctx = callbackContext {
            OverlookSetPlayoutCallbackBlock(ctx, nil)
            OverlookSetRecordingCallbackState(ctx, nil, nil)
            OverlookSetRecordingInputBuffer(ctx, nil, nil, 0, 0)
        }

        inputBufferList?.deallocate()
        inputBufferList = nil
        inputBufferData?.deallocate()
        inputBufferData = nil
        inputBufferCapacityFrames = 0

        stateLock.withLock { state in
            state.delegate = nil
            state.admThread = nil
            state.isInitialized = false
            state.isPlayoutInitialized = false
            state.isRecordingInitialized = false
            state.isPlaying = false
            state.isRecording = false
            state.wantsPlayoutInitialized = false
            state.wantsPlaying = false
            state.wantsRecordingInitialized = false
            state.wantsRecording = false
            state.activeInputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            state.activeOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            state.activeInputBufferFrames = 0
            state.activeOutputBufferFrames = 0
            state.activeMicProcessingLatencyMs = nil
        }
    }

    private func initializePlayoutOnADMThread(notifyParametersChange: Bool) -> Bool {
        let snapshot = stateLock.withLock { $0 }
        guard snapshot.isInitialized else { return false }
        if outputUnit != nil {
            stateLock.withLock { $0.isPlayoutInitialized = true }
            return true
        }

        let deviceID = resolveOutputDeviceID(uid: snapshot.outputDeviceUID)
        guard deviceID != AudioDeviceID(kAudioObjectUnknown),
              let initialInfo = CoreAudioDevices.latencyInfo(for: deviceID, scope: kAudioDevicePropertyScopeOutput) else {
            return false
        }

        CoreAudioDevices.clearSystemPowerSavingHint()
        let grantedFrames = requestLowLatencyBufferFrames(
            deviceID: deviceID,
            scope: kAudioDevicePropertyScopeOutput,
            sampleRate: initialInfo.sampleRate
        )
        let info = CoreAudioDevices.latencyInfo(for: deviceID, scope: kAudioDevicePropertyScopeOutput) ?? initialInfo

        let effectiveFrames = grantedFrames > 0 ? grantedFrames : info.bufferFrameSizeFrames
        let sampleRate = info.sampleRate > 0 ? info.sampleRate : 48_000
        let ioBufferDuration = effectiveFrames > 0 ? Double(effectiveFrames) / sampleRate : 0.005
        let preferredChannels = min(max(1, info.channelCount), 2)

        guard let ctx = callbackContext,
              let unit = createHALUnit(deviceID: deviceID, enableInput: false) else {
            return false
        }

        var chosenChannels = preferredChannels
        var configured = configureAudioUnit(
            unit,
            format: makeLinearPCMFormat(sampleRate: sampleRate, channels: chosenChannels),
            formatScope: kAudioUnitScope_Input,
            formatBus: 0,
            callbackProperty: kAudioUnitProperty_SetRenderCallback,
            callbackScope: kAudioUnitScope_Input,
            callbackBus: 0,
            callbackProc: OverlookPlayoutRenderCallback,
            context: ctx
        )
        if !configured && chosenChannels > 1 {
            chosenChannels = 1
            configured = configureAudioUnit(
                unit,
                format: makeLinearPCMFormat(sampleRate: sampleRate, channels: chosenChannels),
                formatScope: kAudioUnitScope_Input,
                formatBus: 0,
                callbackProperty: kAudioUnitProperty_SetRenderCallback,
                callbackScope: kAudioUnitScope_Input,
                callbackBus: 0,
                callbackProc: OverlookPlayoutRenderCallback,
                context: ctx
            )
        }

        guard configured else {
            AudioComponentInstanceDispose(unit)
            return false
        }

        let unitLatency = audioUnitLatencySeconds(unit)
        let totalOutputLatency = info.totalHardwareLatencySeconds + unitLatency

        outputUnit = unit
        stateLock.withLock { state in
            state.outputSampleRate = sampleRate
            state.outputIOBufferDuration = ioBufferDuration
            state.outputChannels = chosenChannels
            state.outputLatency = totalOutputLatency
            state.activeOutputDeviceID = deviceID
            state.activeOutputBufferFrames = effectiveFrames
            state.isPlayoutInitialized = true
            state.wantsPlayoutInitialized = true
        }

        if notifyParametersChange, let delegate = snapshot.delegate {
            let isOnADM = self.stateLock.withLock { state -> Bool in
                state.admThread.map { pthread_equal(pthread_self(), $0) != 0 } ?? false
            }
            if isOnADM {
                delegate.notifyAudioOutputParametersChange()
            } else {
                delegate.dispatchSync {
                    delegate.notifyAudioOutputParametersChange()
                }
            }
        }
        return true
    }

    private func startPlayoutOnADMThread() -> Bool {
        let snapshot = stateLock.withLock { $0 }
        guard snapshot.isPlayoutInitialized, let unit = outputUnit, let ctx = callbackContext else {
            return false
        }
        if snapshot.isPlaying {
            stateLock.withLock { $0.wantsPlaying = true }
            return true
        }
        if let delegate = snapshot.delegate {
            OverlookSetPlayoutCallbackBlock(ctx, delegate.getPlayoutData)
        }
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            OverlookSetPlayoutCallbackBlock(ctx, nil)
            return false
        }
        stateLock.withLock {
            $0.isPlaying = true
            $0.wantsPlaying = true
        }
        return true
    }

    private func stopPlayoutOnADMThread() -> Bool {
        guard let unit = outputUnit else {
            if let ctx = callbackContext {
                OverlookSetPlayoutCallbackBlock(ctx, nil)
            }
            stateLock.withLock { $0.isPlaying = false }
            return true
        }
        let wasPlaying = stateLock.withLock { $0.isPlaying }
        if !wasPlaying {
            if let ctx = callbackContext {
                OverlookSetPlayoutCallbackBlock(ctx, nil)
            }
            return true
        }
        let status = AudioOutputUnitStop(unit)
        if let ctx = callbackContext {
            OverlookSetPlayoutCallbackBlock(ctx, nil)
        }
        guard status == noErr else { return false }
        stateLock.withLock { $0.isPlaying = false }
        return true
    }

    private func initializeRecordingOnADMThread(notifyParametersChange: Bool) -> Bool {
        let snapshot = stateLock.withLock { $0 }
        guard snapshot.isInitialized else { return false }
        if inputUnit != nil {
            stateLock.withLock { $0.isRecordingInitialized = true }
            return true
        }

        let deviceID = resolveInputDeviceID(uid: snapshot.inputDeviceUID)
        guard deviceID != AudioDeviceID(kAudioObjectUnknown),
              let initialInfo = CoreAudioDevices.latencyInfo(for: deviceID, scope: kAudioDevicePropertyScopeInput),
              initialInfo.channelCount > 0 else {
            return false
        }

        CoreAudioDevices.clearSystemPowerSavingHint()
        let grantedFrames = requestLowLatencyBufferFrames(
            deviceID: deviceID,
            scope: kAudioDevicePropertyScopeInput,
            sampleRate: initialInfo.sampleRate
        )
        let info = CoreAudioDevices.latencyInfo(for: deviceID, scope: kAudioDevicePropertyScopeInput) ?? initialInfo

        let effectiveFrames = grantedFrames > 0 ? grantedFrames : info.bufferFrameSizeFrames
        let sampleRate = info.sampleRate > 0 ? info.sampleRate : 48_000
        let ioBufferDuration = effectiveFrames > 0 ? Double(effectiveFrames) / sampleRate : 0.005
        // WebRTC's ObjCAudioDeviceModule initializes AudioDeviceBuffer for mono capture unless stereo recording is negotiated.
        let chosenChannels = 1

        guard let ctx = callbackContext,
              let unit = createHALUnit(deviceID: deviceID, enableInput: true) else {
            return false
        }

        allocateInputBuffer(
            sampleRate: sampleRate,
            grantedBufferFrames: effectiveFrames,
            channels: chosenChannels,
            context: ctx
        )

        let configured = configureAudioUnit(
            unit,
            format: makeLinearPCMFormat(sampleRate: sampleRate, channels: chosenChannels),
            formatScope: kAudioUnitScope_Output,
            formatBus: 1,
            callbackProperty: kAudioOutputUnitProperty_SetInputCallback,
            callbackScope: kAudioUnitScope_Global,
            callbackBus: 0,
            callbackProc: OverlookRecordingInputCallback,
            context: ctx
        )

        guard configured else {
            OverlookSetRecordingInputBuffer(ctx, nil, nil, 0, 0)
            AudioComponentInstanceDispose(unit)
            return false
        }

        let unitLatency = audioUnitLatencySeconds(unit)
        let totalInputLatency = info.totalHardwareLatencySeconds + unitLatency

        inputUnit = unit
        OverlookSetRecordingCallbackState(ctx, unit, nil)

        stateLock.withLock { state in
            state.inputSampleRate = sampleRate
            state.inputIOBufferDuration = ioBufferDuration
            state.inputChannels = chosenChannels
            state.inputLatency = totalInputLatency
            state.activeInputDeviceID = deviceID
            state.activeInputBufferFrames = effectiveFrames
            state.isRecordingInitialized = true
            state.wantsRecordingInitialized = true
        }
        prepareCaptureProcessorOnADMThread(sampleRate: sampleRate, channels: chosenChannels)

        if notifyParametersChange, let delegate = snapshot.delegate {
            let isOnADM = self.stateLock.withLock { state -> Bool in
                state.admThread.map { pthread_equal(pthread_self(), $0) != 0 } ?? false
            }
            if isOnADM {
                delegate.notifyAudioInputParametersChange()
            } else {
                delegate.dispatchSync {
                    delegate.notifyAudioInputParametersChange()
                }
            }
        }
        return true
    }

    private func startRecordingOnADMThread() -> Bool {
        let snapshot = stateLock.withLock { $0 }
        guard snapshot.isRecordingInitialized, let unit = inputUnit, let ctx = callbackContext else {
            return false
        }
        if snapshot.isRecording {
            stateLock.withLock { $0.wantsRecording = true }
            return true
        }
        if let delegate = snapshot.delegate {
            OverlookSetRecordingCallbackState(ctx, unit, delegate.deliverRecordedData)
        }
        startCaptureWorkerIfNeededOnADMThread(context: ctx)
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            stopCaptureWorkerOnADMThread()
            OverlookSetRecordingCallbackState(ctx, unit, nil)
            return false
        }
        stateLock.withLock {
            $0.isRecording = true
            $0.wantsRecording = true
        }
        return true
    }

    private func stopRecordingOnADMThread() -> Bool {
        guard let unit = inputUnit else {
            stopCaptureWorkerOnADMThread()
            if let ctx = callbackContext {
                OverlookSetRecordingCallbackState(ctx, nil, nil)
            }
            stateLock.withLock { $0.isRecording = false }
            return true
        }
        let wasRecording = stateLock.withLock { $0.isRecording }
        if !wasRecording {
            stopCaptureWorkerOnADMThread()
            if let ctx = callbackContext {
                OverlookSetRecordingCallbackState(ctx, unit, nil)
            }
            return true
        }
        let status = AudioOutputUnitStop(unit)
        stopCaptureWorkerOnADMThread()
        if let ctx = callbackContext {
            OverlookSetRecordingCallbackState(ctx, unit, nil)
        }
        guard status == noErr else { return false }
        stateLock.withLock { $0.isRecording = false }
        return true
    }

    private func prepareCaptureProcessorOnADMThread(sampleRate: Double, channels: Int) {
        let (mode, flags) = stateLock.withLock { ($0.noiseCancellationMode, $0.featureFlags) }
        releaseCaptureProcessorOnADMThread()

        guard channels == 1,
              let processor = AudioCapturePipelineFactory.make(mode: mode, flags: flags, sampleRate: sampleRate) else {
            return
        }

        captureProcessor = processor
        activeProcessorRef.withLock { $0 = processor }
        stateLock.withLock { $0.activeMicProcessingLatencyMs = processor.isBypassed ? nil : processor.reportedLatencyMs }
    }

    private func releaseCaptureProcessorOnADMThread() {
        stopCaptureWorkerOnADMThread()
        activeProcessorRef.withLock { $0 = nil }
        captureProcessor?.releaseResources()
        captureProcessor = nil
        stateLock.withLock { $0.activeMicProcessingLatencyMs = nil }
    }

    private func startCaptureWorkerIfNeededOnADMThread(context: OpaquePointer) {
        guard captureWorker == nil,
              let processor = captureProcessor,
              !processor.isBypassed else {
            return
        }
        processor.reset()
        let worker = CaptureProcessingWorker(context: context, processor: processor)
        if worker.start() {
            captureWorker = worker
        }
    }

    private func stopCaptureWorkerOnADMThread() {
        if let worker = captureWorker {
            worker.stop()
            captureWorker = nil
        } else if let ctx = callbackContext {
            OverlookSetCaptureRingEnabled(ctx, false, 0)
        }
    }

    private func reconfigureCaptureProcessorOnADMThread() {
        let snapshot = stateLock.withLock { $0 }
        guard snapshot.isRecordingInitialized else {
            releaseCaptureProcessorOnADMThread()
            onTelemetryChanged?()
            return
        }
        if snapshot.isRecording, let unit = inputUnit {
            // Quiesce the RT callback before resetting ring indices or disposing the previous AU.
            guard AudioOutputUnitStop(unit) == noErr else {
                snapshot.delegate?.notifyAudioInputInterrupted()
                onTelemetryChanged?()
                return
            }
            stopCaptureWorkerOnADMThread()
            prepareCaptureProcessorOnADMThread(sampleRate: snapshot.inputSampleRate, channels: snapshot.inputChannels)
            if let ctx = callbackContext {
                startCaptureWorkerIfNeededOnADMThread(context: ctx)
            }
            if AudioOutputUnitStart(unit) != noErr {
                stopCaptureWorkerOnADMThread()
                stateLock.withLock { $0.isRecording = false }
                snapshot.delegate?.notifyAudioInputInterrupted()
            }
        } else {
            stopCaptureWorkerOnADMThread()
            prepareCaptureProcessorOnADMThread(sampleRate: snapshot.inputSampleRate, channels: snapshot.inputChannels)
        }
        onTelemetryChanged?()
    }

    private func recreateUnitsInPlace(recreateOutput: Bool, recreateInput: Bool) -> Bool {
        let snapshot = stateLock.withLock { $0 }
        var allSucceeded = true

        let shouldRecreateOutput = snapshot.wantsPlayoutInitialized || snapshot.wantsPlaying ||
            snapshot.isPlayoutInitialized || snapshot.isPlaying
        if recreateOutput && shouldRecreateOutput {
            let wasPlaying = snapshot.wantsPlaying || snapshot.isPlaying
            _ = stopPlayoutOnADMThread()
            disposeOutputUnit()

            snapshot.delegate?.notifyAudioOutputInterrupted()

            let initOK = initializePlayoutOnADMThread(notifyParametersChange: false)
            if initOK {
                snapshot.delegate?.notifyAudioOutputParametersChange()
                if wasPlaying && !startPlayoutOnADMThread() {
                    allSucceeded = false
                }
            } else {
                allSucceeded = false
            }
        }

        let shouldRecreateInput = snapshot.wantsRecordingInitialized || snapshot.wantsRecording ||
            snapshot.isRecordingInitialized || snapshot.isRecording
        if recreateInput && shouldRecreateInput {
            let wasRecording = snapshot.wantsRecording || snapshot.isRecording
            _ = stopRecordingOnADMThread()
            disposeInputUnit()

            snapshot.delegate?.notifyAudioInputInterrupted()

            let initOK = initializeRecordingOnADMThread(notifyParametersChange: false)
            if initOK {
                snapshot.delegate?.notifyAudioInputParametersChange()
                if wasRecording && !startRecordingOnADMThread() {
                    allSucceeded = false
                }
            } else {
                allSucceeded = false
            }
        }

        return allSucceeded
    }

    // MARK: - Core Audio Helpers

    private func disposeOutputUnit() {
        if let unit = outputUnit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            outputUnit = nil
        }
        if let ctx = callbackContext {
            OverlookSetPlayoutCallbackBlock(ctx, nil)
        }
        stateLock.withLock { state in
            state.isPlaying = false
            state.isPlayoutInitialized = false
            state.activeOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            state.activeOutputBufferFrames = 0
        }
    }

    private func disposeInputUnit() {
        releaseCaptureProcessorOnADMThread()
        if let unit = inputUnit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            inputUnit = nil
        }
        if let ctx = callbackContext {
            OverlookSetRecordingCallbackState(ctx, nil, nil)
        }
        stateLock.withLock { state in
            state.isRecording = false
            state.isRecordingInitialized = false
            state.activeInputDeviceID = AudioDeviceID(kAudioObjectUnknown)
            state.activeInputBufferFrames = 0
        }
    }

    private func resolveInputDeviceID(uid: String?) -> AudioDeviceID {
        if let uid, let id = CoreAudioDevices.deviceID(forUID: uid) {
            return id
        }
        return CoreAudioDevices.defaultInputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)
    }

    private func resolveOutputDeviceID(uid: String?) -> AudioDeviceID {
        if let uid, let id = CoreAudioDevices.deviceID(forUID: uid) {
            return id
        }
        return CoreAudioDevices.defaultOutputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)
    }

    private func didDeviceParametersChange(
        deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope,
        expectedSampleRate: Double,
        expectedChannels: Int,
        expectedBufferFrames: UInt32
    ) -> Bool {
        guard let info = CoreAudioDevices.latencyInfo(for: deviceID, scope: scope) else {
            return true
        }
        let clampedChannels = scope == kAudioDevicePropertyScopeInput
            ? 1
            : min(max(1, info.channelCount), 2)
        if abs(info.sampleRate - expectedSampleRate) > 1.0 { return true }
        if clampedChannels != expectedChannels { return true }
        if expectedBufferFrames > 0 && info.bufferFrameSizeFrames != expectedBufferFrames { return true }
        return false
    }

    private func requestLowLatencyBufferFrames(
        deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope,
        sampleRate: Double
    ) -> UInt32 {
        let desired = UInt32((sampleRate * 0.005).rounded())
        let target = min(max(desired, 128), 240)
        let granted = CoreAudioDevices.setBufferFrameSize(target, on: deviceID, scope: scope)
        if granted > 0 && granted <= target {
            return granted
        }
        let fallback = CoreAudioDevices.setBufferFrameSize(256, on: deviceID, scope: scope)
        if fallback > 0 && (granted == 0 || fallback < granted) {
            return fallback
        }
        return granted > 0 ? granted : fallback
    }

    private func audioUnitLatencySeconds(_ unit: AudioComponentInstance) -> TimeInterval {
        var latency: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_Latency,
            kAudioUnitScope_Global,
            0,
            &latency,
            &size
        )
        guard status == noErr, latency.isFinite, latency >= 0 else { return 0 }
        return latency
    }

    private func makeLinearPCMFormat(sampleRate: Double, channels: Int) -> AudioStreamBasicDescription {
        let bytesPerFrame = UInt32(channels * MemoryLayout<Int16>.size)
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    private func configureAudioUnit(
        _ unit: AudioComponentInstance,
        format: AudioStreamBasicDescription,
        formatScope: AudioUnitScope,
        formatBus: AudioUnitElement,
        callbackProperty: AudioUnitPropertyID,
        callbackScope: AudioUnitScope,
        callbackBus: AudioUnitElement,
        callbackProc: @escaping AURenderCallback,
        context: OpaquePointer
    ) -> Bool {
        var maxFrames: UInt32 = 4096
        let maxFramesStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard maxFramesStatus == noErr else { return false }

        var mutableFormat = format
        var status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            formatScope,
            formatBus,
            &mutableFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else { return false }

        var callback = AURenderCallbackStruct(
            inputProc: callbackProc,
            inputProcRefCon: UnsafeMutableRawPointer(context)
        )
        status = AudioUnitSetProperty(
            unit,
            callbackProperty,
            callbackScope,
            callbackBus,
            &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else { return false }

        return AudioUnitInitialize(unit) == noErr
    }

    private func createHALUnit(deviceID: AudioDeviceID, enableInput: Bool) -> AudioComponentInstance? {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return nil }

        var unit: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &unit) == noErr, let unit else { return nil }

        var inputFlag: UInt32 = enableInput ? 1 : 0
        var outputFlag: UInt32 = enableInput ? 0 : 1
        var device = deviceID
        let ok = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &inputFlag, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &outputFlag, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        guard ok else {
            AudioComponentInstanceDispose(unit)
            return nil
        }

        return unit
    }

    private func allocateInputBuffer(
        sampleRate: Double,
        grantedBufferFrames: UInt32,
        channels: Int,
        context: OpaquePointer
    ) {
        let capacityFrames = max(4096, max(grantedBufferFrames * 4, UInt32(sampleRate * 0.1)))
        let bytes = Int(capacityFrames) * channels * MemoryLayout<Int16>.size

        if inputBufferList == nil {
            inputBufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
        }
        if inputBufferCapacityFrames < capacityFrames || inputBufferData == nil {
            inputBufferData?.deallocate()
            inputBufferData = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<Int16>.alignment)
            inputBufferCapacityFrames = capacityFrames
        }

        if let abl = inputBufferList, let data = inputBufferData {
            abl.pointee.mNumberBuffers = 1
            abl.pointee.mBuffers.mNumberChannels = UInt32(channels)
            abl.pointee.mBuffers.mDataByteSize = UInt32(bytes)
            abl.pointee.mBuffers.mData = data
            OverlookSetRecordingInputBuffer(context, abl, data, inputBufferCapacityFrames, UInt32(channels))
        }
    }
}
#endif
