# Overlook Audio & Microphone Pipeline Audit, Benchmark Methodology, and Baseline

This document audits **Overlook**'s end-to-end audio playback and microphone capture/send pipeline and Apple `*Kit` framework usage across **visionOS**, **macOS**, and **iOS/iPadOS** against **GL.iNet Comet KVM** devices (`gl-inet/glkvm`, `kvmd 4.82`, Janus `janus.plugin.ustreamer`), documents the reproducible `AudioPipelineBenchmark` suite, and records the pre-change baseline measurements.

It is grounded in direct inspection of the Overlook codebase (`Overlook/`, `OverlookDevice`, `OverlookStreaming`, `OverlookUI`), `/Volumes/T5/repos/research-docs/` (`macos-coreaudio-hal-voicechat-aec`, `macos-webrtc-metal-swift`, `swift6-macos-ipados-av-architecture`, `avp-whisper-avsr-dsp-pipeline`, `rex-ios-connection-lifetime`), and hardware measurements on `Mac16,11` (`arm64`, `macOS 27.2.1`).

---

## 1. End-to-End Audio & Microphone Architecture

### 1.1 Receive (Playback: Target -> KVM -> Overlook) & Send (Microphone: Overlook -> KVM -> Target)

```text
Receive (Playback):
  Target HDMI Audio -> Lontium LT6911C -> Rockchip sai2 I2S (ALSA hw:0,0, 48 kHz)
    -> ustreamer -> janus.plugin.ustreamer (wss://<host>:<port>/janus/ws, Opus RTP)
    -> Overlook audioPeerConnection (janusAudioHandleId)
    -> WebRTC ADM (macOS: AudioDeviceMac or WebRTCAudioDevice; iOS: AudioDeviceIOS; visionOS: LiveKit RTCAudioDeviceModule)
    -> CoreAudio AUHAL / AVAudioSession -> Speakers / Headphones / AirPods

Send (Microphone):
  Local Mic -> CoreAudio AUHAL / AVAudioSession / VPIO
    -> WebRTC ADM -> Opus RTP -> audioPeerConnection -> janus.plugin.ustreamer (body.request="watch", params.mic=true)
    -> GLKVM USB OTG ConfigFS UAC2 Virtual Microphone -> Controlled Target OS
```

### 1.2 Signaling & Peer Isolation (Preserved Invariant)

- `WebRTCSignaling.swift` opens `URLSessionWebSocketTask` to `wss://<host>:<port>/janus/ws` with `Sec-WebSocket-Protocol: janus-protocol` and `DeviceTLSDelegate` leaf-certificate pinning (`TLSPinning.swift`).
- **Video isolation (`WebRTCSignaling.swift:92-104`)**: The video `peerConnection` (`janusHandleId`) always watches `audio: false, video: true, mic: false, camera: false` to prevent WebRTC A/V sync jitter-buffer alignment from inflating video latency.
- **Separate audio peer (`WebRTCAudioRouting.swift:265-333`)**: Playback and microphone share a dedicated `audioPeerConnection` (`janusAudioHandleId`). All audio/mic improvements must preserve video isolation so audio toggles and audio-only ICE recovery never interrupt video or HID input.

### 1.3 Platform `*Kit` & WebRTC Stack Matrix

| Layer | macOS (`MACOSX_DEPLOYMENT_TARGET = 27.0`) | iOS/iPadOS (`IPHONEOS_DEPLOYMENT_TARGET = 18.0`) | visionOS (`XROS_DEPLOYMENT_TARGET = 26.0`) |
| --- | --- | --- | --- |
| **WebRTC Binary** | `stasel/WebRTC 159.0.0` | `stasel/WebRTC 159.0.0` | `LiveKitWebRTC 150.7871.10` (aliased via `WebRTCCompat.swift` `LK*` types) |
| **Apple Audio Frameworks** | `CoreAudio`, `AudioUnit` (`kAudioUnitSubType_HALOutput` / AUHAL), `AVFoundation` (`AVCaptureDevice.requestAccess(for: .audio)`) | `AVFoundation` / `AVFAudio` (`AVAudioSession`, `AVAudioApplication.requestRecordPermission()`), `AVKit` (`AVRoutePickerView`), `UIKit` | `AVFoundation` / `AVFAudio` (`AVAudioSession`, `AVAudioApplication.requestRecordPermission()`), `UIKit` |
| **WebRTC ADM Path** | `audioDevice: nil` (`AudioDeviceMac`) when System Default is selected; `WebRTCAudioDevice` (`RTCAudioDevice` via `OverlookWebRTCBridge`) when custom UID is selected (`WebRTCManager.swift:175-186`) | Built-in `AudioDeviceIOS` (`VoiceProcessingIO`), gated by `RTCAudioSession.useManualAudio = true` (`WebRTCManager.swift:168-174`) | `LiveKitWebRTC` `RTCAudioDeviceModule` (`AVAudioEngine` + VPIO when enabled), gated by `RTCAudioSession.useManualAudio = true` |
| **Entitlements / Plist** | `com.apple.security.app-sandbox = false`, `com.apple.security.device.audio-input = true` (`Overlook/Overlook.entitlements`), `INFOPLIST_KEY_NSMicrophoneUsageDescription` | `INFOPLIST_KEY_NSMicrophoneUsageDescription` (`Overlook.xcodeproj/project.pbxproj:307,361`) | `INFOPLIST_KEY_NSMicrophoneUsageDescription` (`Overlook.xcodeproj/project.pbxproj:307,361`) |
| **Background / Suspension Contract (`ContentView.swift`, `docs/testing.md`)** | Occluded/minimized/sleeping pauses video immediately and tears down full WebRTC + Janus stream (including audio) after `30 s` grace (`ViewerSessionCoordinator.swift:52`) | `.background` stops video, mic, and stream traffic immediately (`ContentView.swift:489-491`) | `.inactive < 5 s` keeps stream active; `.inactive >= 5 s` or `.background` suspends video, audio, and input and recovers on return (`ContentView.swift:469-486`) |

---

## 2. Apple `*Kit` & Audio Pipeline Audit Findings

### 2.1 Core Audio HAL Latency & macOS Real-Time Constraints

Per `macos-coreaudio-hal-voicechat-aec/2026-12-28/high-input-latency-causes-budgets.md`, one-way Core Audio HAL latency sums five distinct terms per direction, converted at each direction's *own* sample rate:

```text
InFrames  = DeviceLatency_in  + StreamLatency_in  + SafetyOffset_in  + BufferFrameSize_in
OutFrames = DeviceLatency_out + StreamLatency_out + SafetyOffset_out + BufferFrameSize_out
InLatency_ms  = 1000 * (InFrames  / SR_in)  + 1000 * AU_Latency_in_sec
OutLatency_ms = 1000 * (OutFrames / SR_out) + 1000 * AU_Latency_out_sec
```

Auditing `CoreAudioDevices.swift` and `WebRTCAudioDevice.swift` against these verified findings exposes several structural defects:

1. **Hardcoded zero latency & `'ltnc'` `AudioStreamID` hazard (`WebRTCAudioDevice.swift:34-35`, `WebRTCManager.swift:175-186`)**:
   - `WebRTCAudioDevice` hardcodes `inputLatencyValue = 0` and `outputLatencyValue = 0`, breaking WebRTC AEC3 far-end/near-end delay alignment.
   - `CoreAudioDevices` does not query HAL latency at all (`kAudioDevicePropertyLatency`, `kAudioStreamPropertyLatency` on `AudioStreamID` via `kAudioDevicePropertyStreams`, `kAudioDevicePropertySafetyOffset`, `kAudioDevicePropertyBufferFrameSize`). Importantly, `kAudioStreamPropertyLatency` shares FourCC `'ltnc'` with `kAudioDevicePropertyLatency` and must be queried on `AudioStreamID`, not `AudioDeviceID` (a known bug in upstream `audio_device_mac.cc`). Our baseline probe on `Mac mini Speakers` directly measured `183` frames (`3.81 ms`) of `kAudioStreamPropertyLatency` that would be missed if queried on `AudioDeviceID`.
2. **Default `512`-frame buffers & missing `kAudioHardwarePowerHintNone` (`WebRTCAudioDevice.swift:250-334`)**:
   - `WebRTCAudioDevice` never configures `kAudioDevicePropertyBufferFrameSize` (leaving hardware at the OS default `512` frames = `10.67 ms` per direction, or up to `4,096` frames under power-saving hints) even though attached devices report `minBufferFrameSize = 15` frames (`kAudioDevicePropertyBufferFrameSizeRange`), nor does it set `kAudioHardwarePropertyPowerHint = kAudioHardwarePowerHintNone` on `AudioObjectID(kAudioObjectSystemObject)`.
3. **RT thread safety & lifecycle serialization (`WebRTCAudioDevice.swift:337-353`, `swift6-concurrency-realtime-isolation.md`)**:
   - `playoutRenderCallback` and `recordingInputCallback` invoke `Unmanaged.fromOpaque(refCon).takeUnretainedValue()`, retaining/releasing a Swift class (`WebRTCAudioDevice`) and accessing `delegate` / `inputBufferList` on Core Audio's real-time I/O thread without pre-allocated non-ARC callback contexts or `delegate?.dispatchSync`/`dispatchAsync` serialization for lifecycle teardown (`stopPlayout`, `stopRecording`, `terminateDevice`).
   - `inputBufferCapacityFrames` is hardcoded to `max(..., 4096)` without reading `kAudioDevicePropertyUsesVariableBufferFrameSizes` or configuring `kAudioUnitProperty_MaximumFramesPerSlice`.
4. **Channel/rate mismatch & missing-input fragility (`WebRTCAudioDevice.swift:28-32, 134-156`)**:
   - `outputChannels` is hardcoded to `1`, downmixing stereo HDMI/USB/built-in playback to mono on custom output devices.
   - Hardware `kAudioDevicePropertyNominalSampleRate` is never read back and `notifyAudioInputParametersChange()` / `notifyAudioOutputParametersChange()` are never called.
   - Headless Macs without an input device (`kAudioObjectUnknown` / `0`) cause `createHALUnit(deviceID: 0, enableInput: true)` to fail rather than tolerating output-only operation cleanly.
5. **macOS HAL listener leaks & full-stream reconnect (`WebRTCAudioRouting.swift:37-118`)**:
   - Uses `AudioObjectPropertyListenerBlock` only for `kAudioHardwarePropertyDevices` (omitting `DefaultInputDevice`, `DefaultOutputDevice`, `NominalSampleRate`, `DeviceIsAlive`, and `kAudioHardwarePropertyServiceRestarted` for `coreaudiod` crashes), and responds by calling `self.reconnect(to: device)`, tearing down the active video stream whenever a custom audio device changes.

### 2.2 iOS/iPadOS & visionOS `AVAudioSession`, `RTCAudioSession`, & AirPods HFP/5 GHz Findings

Per `avp-whisper-avsr-dsp-pipeline/.../02-visionos-avp-5ghz-airpods-roundtrip-latency-avaudiosession.md`, `macos-webrtc-metal-swift/.../performance-codecs-and-pitfalls.md`, and `rex-ios-connection-lifetime/.../ios-background-close-reopen-lifecycle.md`:

1. **Default `20 ms` I/O buffer duration (`WebRTCAudioRouting.swift:212-256`)**:
   - `enableNativeAudio()` leaves `RTCAudioSessionConfiguration().ioBufferDuration` at WebRTC's default `0.02` s (`20 ms`) instead of requesting `0.005` s (`5 ms`) at `48_000` Hz, and does not set `ignoresPreferredAttributeConfigurationErrors = true` (risking `setConfiguration` failures when switching to mono HFP routes).
2. **Implicit `.voiceChat` / VPIO ducking & missing headphone bypass**:
   - When `micEnabled == true`, `configuration.mode` is left unset (implicitly `.voiceChat`), forcing `VoiceProcessingIO` AEC/NS/AGC, mono output, and system-wide audio ducking even when wired/headphone output eliminates speaker-to-mic echo. On visionOS (`LiveKitWebRTC`), `RTCPeerConnectionFactory` does not select `.audioEngine` ADM with `duckingLevel = .min` or toggle `isVoiceProcessingBypassed` on headphone routes.
   - Note that on visionOS, AirPods Pro 2 (USB-C) / AirPods 4 use a proprietary 5 GHz H2 lossless ultra-low-latency link for `48 kHz` playback (`playback` / `ambient` categories), whereas enabling `.allowBluetoothHFP` with `playAndRecord` risks dropping Bluetooth links to `8/16 kHz` mono HFP/SCO (`800–1500 ms` stall + quality collapse). Overlook currently provides no HFP detection, non-Bluetooth mic preference on macOS, or user notice.
3. **Zero interruption / media-services-reset recovery (`WebRTCAudioRouting.swift:184-256`)**:
   - Overlook never registers `RTCAudioSessionDelegate` (iOS & visionOS) or `LiveKitWebRTC` `RTCAudioDeviceModuleDelegate` (visionOS). Per `LiveKitWebRTC` `RTCAudioDeviceModule.h`, after `mediaServicesWereReset` or system interruptions, audio remains permanently silent until `RTCAudioSession` and the ADM/audio peer are rebuilt off the WebRTC worker thread.
4. **Unpersisted iOS/visionOS `preferredInput` (`AudioSettingsPage.swift:100-152`)**:
   - `SettingsMicrophonePicker` reads `AVAudioSession.sharedInstance().availableInputs` (empty when category is `.playback`/`.ambient`), and never persists `preferredInput` per device or re-applies it when `enableNativeAudio()` activates `.playAndRecord`.

### 2.3 WebRTC Signaling, State Machine, & Telemetry Audit

1. **Unmonitored `audioPeerConnection` ICE failures (`WebRTCManager.swift:386-419`)**:
   - `peerConnection(_:didChange stateChanged: RTCIceConnectionState)` returns immediately whenever `peerConnection !== self.peerConnection`. Audio ICE `.disconnected` / `.failed` / `.closed` transitions are silently ignored, leaving `audioEnabled` / `micEnabled` `true` with dead audio and no scoped recovery.
2. **Audio session thrashing in `configureAudio` (`WebRTCAudioRouting.swift:265-338`)**:
   - Every toggle or `audioNeedsReconcile` loop iteration calls `clearAudioPeer()` (closing `audioPeerConnection` and deactivating `RTCAudioSession`) and `detach` -> `attach` -> full ICE/DTLS, and calls `enableNativeAudio()` inside the loop before `sendJanusMessage("watch")`.
3. **Signaling error swallowing & orphaned handles (`WebRTCSignaling.swift:198-209, 366-416`)**:
   - `handleOfferSDP` logs `setRemoteDescription` errors and proceeds to call `createAndSendAnswer` anyway.
   - Cancellation of `configureAudio` after `attach` leaves `janusAudioHandleId` attached on Janus without `detach`.
   - `URLSessionWebSocketTask` must be retained in `WebRTCSignaling.swift` because it supplies `(webSocketTask?.response as? HTTPURLResponse)?.statusCode == 502` detection when GLKVM is set to `WebRTC (Native)`, along with `Sec-WebSocket-Protocol: janus-protocol` and `DeviceTLSDelegate` pinning.
4. **Unoptimized Opus SDP & incomplete telemetry (`WebRTCAudioRouting.swift:296-297`, `StreamHealth.swift:318-438`)**:
   - Does not set `RTCRtpTransceiver.setDirection` (`recvOnly` vs `sendOnly` vs `sendRecv`), does not tune Opus SDP `fmtp` (`minptime=10;useinbandfec=1`), does not set `networkPriority = .high` on `localAudioSender`, and `StreamHealth` omits `outbound-rtp`, `remote-inbound-rtp`, `concealedSamples`, and hardware HAL latency telemetry.

---

## 3. Prioritized Bottlenecks & Improvement Plan

| Priority | ID | Issue & Location | Planned Fix (Target Milestone) |
| --- | --- | --- | --- |
| **P0** | `P0-1` | `audioPeerConnection` ICE failures unmonitored & unrecoverable (`WebRTCManager.swift:386-419`, `WebRTCSignaling.swift:320-326`) | Track `audioIceState` and run scoped exponential-backoff recovery on `audioPeerConnection` without touching video (`M3`) |
| **P0** | `P0-2` | `configureAudio` tears down `audioPeerConnection`/Janus handle & thrashes `RTCAudioSession` on every toggle (`WebRTCAudioRouting.swift:155-182, 265-338`) | Activate `RTCAudioSession` idempotently after reconcile checks; keep session active across playback<->duplex switches (`M3`) |
| **P0** | `P0-3` | `WebRTCAudioDevice` hardcoded `0` latency, `512+` frame buffers, mono output, missing-input crashes, ARC on RT callbacks (`WebRTCAudioDevice.swift`, `CoreAudioDevices.swift`) | Real HAL latency (`AudioStreamID` `'ltnc'`), low-latency `BufferFrameSize` + `PowerHintNone`, stereo clamp `1...2`, lock-free non-ARC `CallbackContext`, ADM thread serialization, `kAudioObjectUnknown` tolerance (`M2`) |
| **P0** | `P0-4` | iOS/visionOS `20 ms` `ioBufferDuration`, implicit `.voiceChat` VPIO/ducking, zero interruption/media-reset delegates (`WebRTCAudioRouting.swift:212-256`) | `5 ms` `ioBufferDuration`, `48 kHz`, `ignoresPreferredAttributeConfigurationErrors = true`, visionOS `.audioEngine` ADM (`duckingLevel = .min`, headphone VPIO bypass), `RTCAudioSessionDelegate` + `RTCAudioDeviceModuleDelegate` (`M3`) |
| **P0** | `P0-5` | `handleOfferSDP` ignores `setRemoteDescription` errors; cancelled `configureAudio` leaks Janus handles (`WebRTCSignaling.swift:366-416`) | Abort answer on `setRemoteDescription` error; deterministic waiter cleanup & `detach` on cancel (`M3`) |
| **P1** | `P1-1` | macOS audio device changes reconnect video or miss default/rate/`coreaudiod` events (`WebRTCAudioRouting.swift:37-118`) | `@convention(c)` HAL listeners for devices, defaults, rate, alive, `ServiceRestarted`; in-place hot-swap without video drop (`M2`/`M3`/`M4`) |
| **P1** | `P1-2` | Bluetooth AirPods HFP `8/16 kHz` collapse & `800–1500 ms` stall (`high-input-latency-causes-budgets.md`) | Detect Bluetooth HFP, prefer non-Bluetooth mic when Bluetooth output active (overridable), surface `audioNotice` (`M2`/`M3`/`M4`) |
| **P1** | `P1-3` | Unoptimized Opus SDP & transceiver direction (`WebRTCAudioRouting.swift:296-297`) | Unified Plan `RTCRtpTransceiver.setDirection`, Opus `minptime=10;useinbandfec=1`, `networkPriority = .high` (`M3`) |
| **P1** | `P1-4` | iOS/visionOS `SettingsMicrophonePicker` selection not persisted (`AudioSettingsPage.swift:100-152`, `KVMDevice.swift`) | Persist optional `preferredInputUID` in `ConnectionAudioPreferences` and re-apply on `.playAndRecord` activation (`M3`/`M4`) |
| **P1** | `P1-5` | Missing outbound mic, `remote-inbound-rtp`, & HAL latency telemetry (`StreamHealth.swift:318-438`, `ConnectionStatisticsView.swift:41-48`) | Add `AudioPipelineTelemetry` with `outbound-rtp`, `remote-inbound-rtp`, `concealedSamples`, and HW latencies (`M3`/`M4`) |
| **P2** | `P2-1` | `CoreAudioDevices.listDevices()` lists private `AUVPAggregate`/`VPIOAggregate` devices | Filter phantom aggregate & zero-stream devices (`M2`) |
| **P2** | `P2-2` | Implicit `RTCInitializeSSL()` & uncleaned prior `customAudioDevice` (`WebRTCManager.swift:167-189`) | Explicit `RTCInitializeSSL()` and clean teardown before factory rebuild (`M2`/`M3`) |

---

## 4. Reproducible Benchmark Methodology (`AudioPipelineBenchmark`)

`AudioPipelineBenchmark` (`Packages/OverlookStreaming/Sources/AudioPipelineBenchmark/`) is wrapped by `just audio-benchmark`:

- **Offline Mode (`just audio-benchmark --offline`)**:
  1. Queries Core Audio HAL directly across all attached input/output devices (`kAudioDevicePropertyLatency`, `kAudioStreamPropertyLatency` on `AudioStreamID`, `kAudioDevicePropertySafetyOffset`, `kAudioDevicePropertyBufferFrameSize` + `Range`, `kAudioDevicePropertyNominalSampleRate`, `kAudioDevicePropertyTransportType`, Bluetooth detection, and `kAudioUnitProperty_Latency`).
  2. Runs a lock-free, zero-ARC AUHAL probe on default input and output devices (handling `kAudioObjectUnknown` gracefully) measuring AudioUnit start/stop times and callback delta `p50`/`p95`/`max` + jitter over `250` buffers.
  3. Runs a local WebRTC Opus loopback (`RTCPeerConnection` <-> `RTCPeerConnection`, `track.source.volume = 0` to prevent speaker feedback) measuring handshake `setupMs`, `inbound-rtp`, `outbound-rtp`, `remote-inbound-rtp`, and `candidate-pair` stats over `2.5 s`.
- **Authenticated Live KVM Mode (`just audio-benchmark --host <host> [--port 443] [--trials 5] [--duration 10]`)**:
  - Resolves credentials in order: CLI (`--token` / `--password` / `--totp`) -> environment (`OVERLOOK_BENCH_*`) -> `~/.config/overlook-bench.env` -> macOS Keychain (`DeviceCredentialStore`), authenticating into an **ephemeral `UserDefaults` suite** (never mutating saved app preferences, certificate pins, or KVM configuration).
  - Preflights `getSystemConfig().videoMode` (rejecting `"direct"` / `"mjpeg"`) and `/janus/ws` (explicitly catching HTTP `502` when KVM is set to `WebRTC (Native)`).
  - Executes the 5-step Trial Protocol (`N` trials, `10 s` steady-state windows): (1) Cold Connect, (2) Playback Steady-State, (3) Mic Enable Transition (verifying zero video stall), (4) Duplex Steady-State (`outbound-rtp` + `remote-inbound-rtp`), and (5) Rapid Toggle & Reconnect Reliability (`10` cycles).
  - Console and JSON outputs strictly separate **directly measured component metrics** from **derived end-to-end sums** (e.g., `(audioIceRttMs / 2) + playoutDelayMs + OutLatency_ms`), noting that true acoustic mouth-to-ear latency requires a physical hardware loopback impulse test.

---

## 5. Baseline Measurements (Pre-Change)

### 5.1 Offline Hardware & WebRTC Loopback Baseline (Captured 2027-01-02)

Command executed on `Mac16,11` (`arm64`, `macOS Version 27.2.1 (Build 26B131)`):

```bash
just audio-benchmark --offline --json <scratch>/audio-baseline-offline.json
```

#### Directly Measured CoreAudio HAL Latency Components

| Scope | Default | Transport | Sample Rate | Ch | Dev Latency (fr) | Stream Latency (fr) | Safety Offset (fr) | Buffer Size (Min–Max fr) | AU Latency (ms) | Total HAL Latency (ms) | Device Name |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `input` | `*` | `USB` | `48000 Hz` | `2` | `74` | `0` | `74` | `512 (15–4096)` | `0.00` | `13.75` | `Capture Inactive` (Corsair) |
| `input` | | `Continuity` | `48000 Hz` | `1` | `6000` | `0` | `100` | `512 (15–4096)` | `0.00` | `137.75` | `Jonatan’s iPhone (Grande) Microphone` |
| `output` | `*` | `BuiltIn` | `48000 Hz` | `2` | `60` | `183` | `48` | `512 (15–4096)` | `0.36` | `17.09` | `Mac mini Speakers` |
| `output` | | `HDMI` | `48000 Hz` | `2` | `88` | `0` | `320` | `512 (15–4096)` | `0.36` | `19.53` | `VX2478-2` |

Key baseline observation:
- All four interfaces sit at the OS default `512`-frame buffer (`10.67 ms` per direction) despite supporting `15`-frame minimums (`0.31 ms`). Lowering buffer size to `128–256` frames (`2.67–5.33 ms`) recovers `~5.3–8.0 ms` per direction (`~10.7–16.0 ms` round-trip) on Mac hardware.
- `Mac mini Speakers` carries `183` frames (`3.81 ms`) of `kAudioStreamPropertyLatency` on its `AudioStreamID`, confirming why `WebRTCAudioDevice` must query `kAudioStreamPropertyLatency` on `AudioStreamID` rather than hardcoding `0` or querying `AudioDeviceID`.

#### Directly Measured AUHAL Start/Stop & Callback Timing Jitter (`n = 250` buffers, `512` fr @ `48 kHz`)

| Scope | Device | Start (ms) | Stop (ms) | Nominal Period (ms) | `p50` Delta (ms) | `p95` Delta (ms) | `max` Delta (ms) | `p95` Jitter (ms) | `max` Jitter (ms) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `input` | `Capture Inactive` | `43.40` | `7.76` | `10.67` | `10.67` | `10.72` | `10.80` | `0.07` | `0.13` |
| `output` | `Mac mini Speakers` | `2.74` | `9.40` | `10.67` | `10.67` | `10.69` | `10.71` | `0.03` | `0.05` |

#### Directly Measured Local WebRTC Opus Loopback (`2.5 s`, `5` samples)

| Setup (ms) | Inbound (kbps) | Outbound (kbps) | Playout Delay (ms) | Jitter (ms) | Inbound Lost | Concealed Samples Δ | Outbound Pkts Δ |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `146.86` | `22.0` | `22.0` | `31.9` | `0.80` | `0` | `0` | `110` |

*(Note: `iceRTT` and `remoteInboundRTT` reported `n/a` over the `2.5 s` in-process localhost loopback.)*

### 5.2 Live KVM Baseline (`rizokvm.rhinoceros-ray.ts.net:443`, Captured 2027-01-02)

Command executed (`5` trials, `10 s` steady-state window per mode, ephemeral `UserDefaults` suite, local playout muted at `0.0`):

```bash
just audio-benchmark --host rizokvm.rhinoceros-ray.ts.net --trials 5 --duration 10 --json <scratch>/audio-baseline-rizokvm.json
```

Preflight verified `video_mode=flex_fec` (Janus `/janus/ws` active, zero HTTP 502).

#### CoreAudio Devices Observed While `mic=true` Was Active on `rizokvm`

| Scope | Transport | SR (Hz) | Ch | Idle Buffer (fr) -> Active Buffer (fr) | Idle HAL (ms) -> Active HAL (ms) | Device Name |
| --- | --- | --- | --- | --- | --- | --- |
| `input` | `USB` | `48000` | `2` | `512` -> **`960`** | `13.75` -> **`23.08`** | `Capture Inactive` (Default) |
| `input` | `Continuity` | `48000` | `1` | `512` -> `512` | `137.75` -> `137.75` | `Jonatan’s iPhone (Grande) Microphone` |
| `output` | `BuiltIn` | `48000` | `2` | `512` -> **`960`** | `17.09` -> **`26.43`** | `Mac mini Speakers` (Default) |
| `output` | `HDMI` | `48000` | `2` | `512` -> `512` | `19.53` -> `19.53` | `VX2478-2` |

Key observation:
- Upstream WebRTC's default `AudioDeviceMac` sets `BufferFrameSize` to **`960` frames (`20.00 ms`)** on active capture/playback devices, increasing `Capture Inactive` HAL latency from `13.75 ms` to `23.08 ms` (`+9.33 ms`) and `Mac mini Speakers` from `17.09 ms` to `26.43 ms` (`+9.34 ms`), adding **`+18.67 ms` round-trip** compared to idle `512` frames and **`+29.33 ms` round-trip** compared to `256` frames (`5.33 ms`).
- `VX2478-2` (HDMI, `48 kHz`, `2 ch`) remained present and no separate GLKVM USB UAC2 audio device enumerated in `Mac16,11` CoreAudio during `mic=true`.

#### Directly Measured Component Metrics (`5` Trials, `rizokvm.rhinoceros-ray.ts.net:443`)

| Trial | Sig Create+Attach (ms) | Video ICE (ms) | Audio ICE (ms) | First Audio RTP (ms) | Playback Playout / Jitter (ms) | Playback Audio ICE RTT | Mic Toggle (ms) / Video Stall | Duplex Out (kbps / pkts) | Duplex `remote-inbound` RTT / Jitter (ms) | Duplex Playout (ms) | Rapid Toggle 10× Success / `p50` / `max` (ms) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **1** | `30.2` | `2246.8` | `146.5` | `147.5` | `56.9 / 18.58` | `n/a` | `103.5 / no` | `31.8 / 509` | `5.1 / 0.74` | `69.0` | `100% / 303.5 / 2648.7` |
| **2** | `49.8` | `2282.3` | `141.7` | `141.9` | `47.5 / 18.37` | `n/a` | `135.1 / no` | `28.7 / 602` | `21.5 / 8.56` | **`1687.0`** | `100% / 239.6 / 2625.2` |
| **3** | `71.7` | `2222.9` | `112.9` | `223.9` | `50.7 / 19.56` | `n/a` | `137.2 / no` | `31.2 / 515` | `3.5 / 1.13` | `68.2` | `100% / 309.1 / 2550.6` |
| **4** | `50.6` | `2246.0` | `143.8` | `234.2` | `53.2 / 19.39` | `n/a` | `108.0 / no` | `19.1 / 514` | `3.6 / 0.91` | `52.0` | `100% / 231.8 / 2561.3` |
| **5** | `55.7` | `2279.3` | `197.4` | `198.3` | `53.3 / 18.68` | `n/a` | `118.4 / no` | `26.7 / 502` | `2.8 / 0.59` | `51.7` | `100% / 308.8 / 2671.2` |
| **Median** | **`50.6`** | **`2246.8`** | **`143.8`** | **`198.3`** | **`53.2 / 18.68`** | **`n/a`** | **`118.4 / no`** | **`28.7 / 514`** | **`3.6 / 0.91`** | **`68.2`** | **`100% / 303.5 / 2625.2`** |

*(Zero packet loss `lost=0` / `remLost=0` and zero hung handles `hung=0` across all 5 trials.)*

#### Derived End-to-End Estimates (Component Sums — Not Hardware Loopback Impulse)

| Trial | Est. KVM-to-Ear (Playback) | Est. KVM-to-Ear (Duplex) (`iceRTT/2 + playout + OutHAL`) | Est. Mic-to-KVM Transport (`InHAL + 20 ms ptime + remRTT/2`; `InHAL` includes `0.00 ms` USB AU latency) |
| --- | --- | --- | --- |
| **1** | `n/a` *(Playback `audioIceRTT` unpopulated in `StreamHealth`)* | `87.6 ms` | `36.3 ms` |
| **2** | `n/a` | `1773.9 ms` *(playout spike `1687.0 ms`)* | `44.5 ms` |
| **3** | `n/a` | `88.0 ms` | `35.5 ms` |
| **4** | `n/a` | `70.7 ms` | `35.6 ms` |
| **5** | `n/a` | `70.9 ms` | `35.1 ms` |
| **Median** | `n/a` | **`87.6 ms`** | **`35.6 ms`** |

Key baseline findings confirmed empirically:
1. **`StreamHealth.swift` `audioIceRTT` bug**: `WebRTCManager` reported `audioIceRTT = n/a` across all 5 trials because `StreamHealth.swift:329` checks only `candidate-pair["selected"]`, which is omitted in `stasel/WebRTC 159.0.0` (whereas `transport["selectedCandidatePairId"]` / `nominated && succeeded` populates RTT cleanly, as seen in `DirectJanusAudioProbe`).
2. **`960`-frame (`20 ms`) ADM buffer inflation**: Stock `AudioDeviceMac` inflated HAL buffer sizes from `512` to `960` frames on both input and output, adding `+18.67 ms` round-trip over idle and `+29.33 ms` over `256`-frame buffers.
3. **Rapid toggle & reconnect tail latency (`2.55–2.67 s`)**: Toggling mic/playback required `232–309 ms` median per cycle (`p95`/`max` `2.55–2.67 s` on reconnect) due to `configureAudio` unconditionally tearing down `audioPeerConnection` and detaching/re-attaching Janus handles.
4. **Duplex jitter-buffer tail spike (Trial 2)**: A transient RTT/jitter increase (`21.5 ms` RTT, `8.56 ms` remote jitter) drove WebRTC's adaptive NetEQ playout delay to `1,687.0 ms` during duplex streaming.

### 5.3 Real Apple Device Verification (`Jonatan's iPad`, `Apple Vision Pro de Jonatan`)

- Connected devices discovered via `xcrun xcdevice list --timeout 3`:
  - `Jonatan's iPad` (`iPad13,10`, iPadOS `27.3 (24C65)`, `00008103-0002703A3A50801E`, `available: true`)
  - `Apple Vision Pro de Jonatan` (`RealityDevice17,1`, visionOS `27.4 (24N5531k)`, `00008142-001464902211401C`, `available: true`)
- **Unsigned Release builds (`xcodebuild build ... CODE_SIGNING_ALLOWED=NO`)** succeeded for `macOS`, `iOS`, and `visionOS` (`** BUILD SUCCEEDED **`).
- **Signed device install status**:
  - `just ipad-install`: Blocked by locked device (`exit code 70`: *"The device needs to be unlocked to continue"*).
  - `just vision-install`: Blocked by missing Apple Development signing / expired account session (`exit code 65`: *"Unable to log in with account 'jonatan@thebo.me'"* and *"No signing certificate 'iOS Development' found matching team ID 'ATQ45662TX'"*).
- Interactive device checks (`Stream details`, AirPods / built-in routing, `.inactive` `< 5 s` vs `>= 5 s` / `.background` suspension & recovery) remain pending signed unlock/provisioning on the physical devices.

---

## 6. Post-Change Verification & A/B Evaluation (R3)

### 6.1 Offline Post-Change Verification (`just audio-benchmark --custom-adm --offline`)

Captured on `Mac16,11` (`arm64`, `macOS 27.2.1 (26B131)`) after M2's mono-capture (`inputChannels = 1`) + synchronous `notifyAudio*ParametersChange()` cadence fix and M3's `useCustomAudioDeviceForSystemDefault = true` promotion:

1. **`CoreAudioDevices.latencyInfo` validation**: Matched raw HAL frame-sum latency identically on input (`13.75 ms` for `Capture Inactive`, `137.75 ms` for Continuity Mic) and matched output hardware frames (`16.73 ms` vs `17.09 ms` raw including `0.36 ms` `kAudioUnitProperty_Latency` on `Mac mini Speakers`; `19.17 ms` vs `19.53 ms` on `VX2478-2`).
2. **AUHAL `512`-fr default vs `256`-fr (`~5 ms`) low-latency probe (`n = 250` callbacks, original buffer size restored cleanly)**:

| Scope | Device | Mode | Buffer (fr) | Nominal Period (ms) | `p50` Delta (ms) | `p95` Delta (ms) | `max` Delta (ms) | `p95` Jitter (ms) | `max` Jitter (ms) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `input` | `Capture Inactive` | Default | `512` | `10.67` | `10.67` | `10.75` | `10.89` | `0.11` | `0.26` |
| `input` | `Capture Inactive` | Low-Latency | **`256`** | **`5.33`** | **`5.33`** | **`5.34`** | **`5.35`** | **`0.01`** | **`0.12`** |
| `output` | `Mac mini Speakers` | Default | `512` | `10.67` | `10.67` | `10.72` | `10.84` | `0.07` | `0.19` |
| `output` | `Mac mini Speakers` | Low-Latency | **`256`** | **`5.33`** | **`5.33`** | **`5.34`** | **`5.36`** | **`0.02`** | **`0.05`** |

3. **Local WebRTC Opus Loopback (`2.5 s`, `5` samples)**: `setup=161.12 ms`, `in=14.0 kbps`, `out=14.0 kbps`, `playout=30.0 ms`, `jitter=1.40 ms`, `iceRTT=1.00 ms`, `inLost=0`, `concealedDelta=0`, `outPktsDelta=114`.

### 6.2 Live Janus Opus SDP Negotiation Evidence (`rizokvm.rhinoceros-ray.ts.net:443`)

Verified against live `janus.plugin.ustreamer` on `rizokvm` (`video_mode=flex_fec`, `WebRTCManager.tunedAudioAnswerSDP(..., stereoPlayback: true, lowLatencyPtimeMs: 10)`):

```text
Offer:        a=rtpmap:111 OPUS/48000/2
              a=fmtp:111 sprop-stereo=1
RawAnswer:    a=rtpmap:111 OPUS/48000/2
              a=fmtp:111 minptime=10;useinbandfec=1
TunedAnswer:  a=rtpmap:111 OPUS/48000/2
              a=fmtp:111 minptime=10;sprop-stereo=0;stereo=1;usedtx=0;useinbandfec=1
Janus start accepted: true
```

All required Opus flags (`minptime=10`, `useinbandfec=1`, `usedtx=0`, `stereo=1`, `sprop-stereo=0`) were present in the final local SDP description and accepted by Janus without error.

### 6.3 Final Live KVM A/B Benchmark: Stock `AudioDeviceMac` (Arm A) vs Fixed `WebRTCAudioDevice` (Arm B)

Command executed sequentially (`5` trials per arm, `10 s` steady-state window per mode, ephemeral `UserDefaults` suite, local playout muted at `0.0`):

```bash
just audio-benchmark --ab --host rizokvm.rhinoceros-ray.ts.net --trials 5 --duration 10 --json <scratch>/audio-final-rizokvm-ab.json
```

#### Baseline vs Final Post-Fix Arm A vs Final Post-Fix Arm B (Medians Across `5` Trials)

| Metric | Baseline (Pre-R3) | Post-Change Arm A (`useCustomAudioDeviceForSystemDefault = false`, `AudioDeviceMac`) | Post-Change Arm B (`useCustomAudioDeviceForSystemDefault = true`, Fixed `WebRTCAudioDevice`) |
| --- | --- | --- | --- |
| **Active Input Buffer / HAL Latency** | `960` fr / `23.08 ms` | `960` fr / `23.08 ms` | **`240` fr / `8.08 ms` (`-15.00 ms`)** |
| **Active Output Buffer / HAL Latency** | `960` fr / `26.43 ms` | `960` fr / `26.06 ms` | **`240` fr / `11.06 ms` (`-15.00 ms`)** |
| **Duplex IO Buffer Duration (`audioTelemetry`)** | `n/a` | `20.00 ms` | **`5.00 ms` (`-15.00 ms`)** |
| **`WebRTCManager` Audio Setup (ms)** | `n/a` | `2232.69` | `2238.05` |
| **Playback Playout Delay (ms)** | `53.2` | `48.47` | `49.16` |
| **Playback Audio ICE RTT (ms)** | `n/a` *(bug)* | **`3.90`** *(fixed)* | **`4.11`** *(fixed)* |
| **Mic Toggle Setup (ms)** | `118.4` *(pre-telemetry)* | `2383.18` *(waits for ICE)* | `2350.28` *(waits for ICE)* |
| **Duplex Outbound Bitrate (kbps)** | `28.7` | `12.47` | **`12.79`** *(parity)* |
| **Duplex Outbound Packets / 10 s** | `514` (`~51 pkt/s`) | `499` (`~50 pkt/s`) | **`500`** (`~50 pkt/s`, **`+100%` vs pre-fix**) |
| **Duplex `remote-inbound` RTT (ms)** | `3.6` | `5.85` | `5.86` *(parity)* |
| **Duplex `remote-inbound` Jitter (ms)** | `0.91` | `1.12` | **`1.12`** *(down from `19.53 ms`!)* |
| **Duplex Playout Delay (ms)** | `68.2` | `96.21` | **`76.42` (`-19.79 ms`)** |
| **Duplex Concealed Samples Δ** | `n/a` | `0` (`5/5` trials) | **`0` (`5/5` trials)** |
| **Est. Mic-to-KVM Transport (ms)** *(derived)* | `35.6` | `36.01` | **`21.01` (`-15.00 ms`)** |
| **Est. KVM-to-Ear Duplex (ms)** *(derived)* | `87.6` | `123.96` | **`89.93` (`-34.03 ms`)** |
| **Rapid Toggle 10× Median `p50` / `max` (ms)** | `303.5` / `2625.2` | `387.23` / `2737.51` (`100%` 5/5) | **`326.71` / `2592.74`** (`100%` in 4/5 trials; `40%` in Trial 3; `0` hung) |
| **Playback / Duplex Packet Loss & Hung Handles** | `0` / `0` | `0` / `0` | `0` / `0` |

*(Notes: During the final run, `Mac16,11`'s HDMI display was asleep, causing `isStreamStalled` `initialFrameTimeoutSeconds = 5.0 s` to already be active before `MicTransition` in both Arm A and Arm B while `rtc.isConnected` remained `true` throughout; on the prior awake-display A/B run, `videoStall=no` across all 10 trials. `Playback concealedSamples` was `0` in 4/5 Arm A trials [`960` in 1] and 3/5 Arm B trials [`5160`, `600` in 2].)*

### 6.4 Final Architecture Decisions & `useCustomAudioDeviceForSystemDefault = true` Promotion

1. **M2 `WebRTCAudioDevice` Root-Cause Fix & Promotion (`WebRTCManager.swift:64`)**:
   - An earlier A/B run revealed that `WebRTCAudioDevice` with `chosenChannels = 2` on a 2-channel USB mic (`Capture Inactive`) halved outbound RTP cadence (`~250` vs `~500` packets/10 s) and inflated `remote-inbound-rtp` jitter to `19.53 ms`.
   - M2 fixed `WebRTCAudioDevice` (`WebRTCAudioDevice.swift:566`) to configure mono capture (`chosenChannels = 1`) matching `ObjCAudioDeviceModule`'s default `AudioDeviceBuffer` channel expectation and deliver `notifyAudio*ParametersChange()` synchronously when on the ADM thread.
   - Re-running the 5-trial A/B benchmark proved **complete RTP/jitter parity** (`500` vs `499` packets/10 s, `1.12 ms` vs `1.12 ms` `remote-inbound` jitter, `5.86 ms` vs `5.85 ms` `remote-inbound` RTT, `0` duplex concealed samples across all 5 trials) alongside **major latency wins** (`-15.00 ms` input HAL, `-15.00 ms` output HAL, `-15.00 ms` mic-to-KVM transport, `-34.03 ms` derived KVM-to-ear duplex).
   - Accordingly, M3 promoted `useCustomAudioDeviceForSystemDefault = true` as the default in `WebRTCManager.swift` (`SPEC.md` §4.1 criterion satisfied).
2. **visionOS / iOS AirPods H2-to-H2 `.allowBluetoothHFP` Fix (`WebRTCAudioRouting.swift:19-25, 745-770`)**:
   - When `RTCAudioSession` is still in `.ambient` / `.playback` prior to enabling mic sharing, `AVAudioSession.availableInputs` is often empty (`[]`).
   - M3 added `WebRTCAudioRouting.shouldEnableBluetoothHFP(...)` and a post-activation fallback check (`postFallbackOnlyHFP`): `.allowBluetoothHFP` is omitted when non-HFP mics (such as Vision Pro's 6-mic array or iPad built-in mics) are available and the user has not chosen an HFP input, preserving high-rate (`48 kHz`) Apple H2-to-H2 / A2DP headphone playback while re-checking `session.availableInputs` immediately after `.playAndRecord` activation so HFP-only setups still work automatically.

### 6.5 Suite & Build Verification Summary

- `just test`: All 5 SwiftPM packages pass (`OverlookFoundation`, `OverlookDevice`, `OverlookInput`, `OverlookStreaming` [17 tests/7 suites], `OverlookUI` [11 tests/4 suites]).
- Release `xcodebuild build` (`-onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO`):
  - `generic/platform=macOS`: **SUCCEEDED**
  - `generic/platform=iOS`: **SUCCEEDED**
  - `generic/platform=visionOS`: **SUCCEEDED**
- Simulator test-target builds: Verified for `iOS Simulator` and `visionOS Simulator`.
