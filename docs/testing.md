# Development checks

Run these commands from the repository root on a Mac with Xcode installed. Overlook's code lives in six local Swift packages under `Packages/`; the app target in `Overlook.xcodeproj` is a thin shell. `OverlookStreaming` pins WebRTC in `Package.resolved` (`stasel/WebRTC 159.0.0` for macOS/iPadOS and `LiveKitWebRTC 150.7871.10` for visionOS).

## Build the app

```bash
for configuration in Debug Release; do
  xcodebuild build -project Overlook.xcodeproj -scheme Overlook \
    -configuration "$configuration" -destination 'generic/platform=macOS' \
    -derivedDataPath .build/Development -onlyUsePackageVersionsFromResolvedFile \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO || exit 1
done
```

For iPad, replace `generic/platform=macOS` with `generic/platform=iOS` (device) or `generic/platform=iOS Simulator`. For Apple Vision Pro, use `generic/platform=visionOS` (device) or `generic/platform=visionOS Simulator`. The [Xcode workflow](../.github/workflows/objective-c-xcode.yml) builds Debug and Release for Mac, iPad, and Apple Vision Pro devices.

## Run the Swift package tests

Run the macOS suites across all five test packages with `just`. `SoftwareKeyboardInputTests` runs separately on iOS/visionOS.

```bash
just test
```

Or run them individually:

```bash
swift test --package-path Packages/OverlookFoundation
swift test --package-path Packages/OverlookDevice
swift test --package-path Packages/OverlookInput
swift test --package-path Packages/OverlookStreaming
swift test --package-path Packages/OverlookUI
```

| Package | Suites | Coverage |
| --- | --- | --- |
| `OverlookFoundation` | 5 | App appearance mapping, capture frame color and opacity, display profiles, power profiles, session recovery decisions |
| `OverlookDevice` | 11 | App Intents / `overlook://` URL routing, ATX state and requests, audio preference persistence, device selection, hardware and system config saves, 2FA sign-in, TLS pinning, virtual-drive transfers, `WebSocketHIDTransportTests` |
| `OverlookInput` | 8 | 7 on macOS (exclusive keyboard capture and clipboard routing, `InputDeduplicationAndLatencyTests`, keyboard/paste mapping, `MouseMoveRateTests`, natural scrolling overrides, `PadTouchPointerModelTests`, remote login password typing) + `SoftwareKeyboardInputTests` on iOS/visionOS |
| `OverlookStreaming` | 8 | WebRTC-linked session safety (including pause, resume, OCR capture and disconnect), audio HAL latency math, lock-free `WebRTCAudioDevice`, Opus SDP tuning, audio signaling/ICE recovery, `AudioPipelineTelemetry` parsing, and GPU `MetalVideoView` shader compilation, color conversion, crop, rotation, frame reuse and in-flight texture lifetimes |
| `OverlookUI` | 5 | 4 on macOS (Vision Pro window fitting, pinch targeting, wheel accumulation, momentum and zoomed input alignment, audio coordinator/settings lifecycle) + `PadInputViewGestureTests` on iOS/visionOS |

Device tests use isolated preferences and a fake credential store. The session suite exercises the real settings getter and connection path with an invalid signaling URL so no socket opens and no microphone or KVM is needed. The sign-in suite answers device requests in memory and opens a local port for the reachability check. The power and media tests use simulated devices and temporary files. All suites run with your KVM disconnected.

To verify the iPad software-keyboard tests compile for iOS Simulator:

```bash
(
  cd Packages/OverlookInput
  xcodebuild build-for-testing -scheme OverlookInput \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath .build/ios-dd \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
)
```

## CPU optimization plan

1. **Reproduce the load.** Compare Release builds on the same Mac, power mode, display, window size, KVM, network and remote workload. Record resolution, frame rate, codec, decoder (if reported) and Metal input in **Settings → Connections → Stream details**, then close Settings. Keep audio and OCR off initially. A single Activity Monitor reading cannot separate decode, rendering and network costs.
2. **Measure steady state.** Warm up for 30 seconds. Run `just profile-energy` three times each for a static desktop and repeatable moving content. Discard the first `top` sample of each run and compare median CPU, idle wakeups and memory. Repeat with the viewer minimized for over 35 seconds to check background suspension. Test scrolling, audio, Stream details and OCR separately to isolate their costs.
3. **Attribute the largest cost.** Record the busiest interval with Instruments Time Profiler. If WebRTC decode dominates, check the negotiated decoder and VideoToolbox use before changing codec preferences. If texture uploads dominate, identify which source supplies non-IOSurface or I420 frames. If window updates dominate, compare incoming frame rate with drawable submissions in Metal System Trace and check for redundant redraws. For OCR-only spikes, measure Vision requests separately from streaming.
4. **Accept a change** only if the drop exceeds run-to-run variation at the same delivered frame rate and quality, without worse input latency, packet loss, wakeups or energy use. Check resize, colors, pause/resume and reconnect. Increasing GPU utilization alone is not a goal.

### Isolate renderer CPU time

Run the Release benchmark against `OverlookStreaming`:

```bash
swift run --package-path Packages/OverlookStreaming -c release MetalVideoBenchmark
```

This reports median process CPU microseconds per frame over five 120-frame batches after warm-up, rendering 1920 × 1080 frames offscreen. NV12 redraw reuses the same decoded frame. The fallback cases use buffers without IOSurfaces; both should report zero I420 uploads. The benchmark waits for each command buffer and excludes WebRTC decode, network traffic and window presentation. Use it to compare renderer paths, not to predict Activity Monitor percentages.

### Benchmark audio & microphone latency

Run the Release audio/microphone benchmark offline or against a live KVM (`Video → Transfer = WebRTC`):

```bash
just audio-benchmark --offline
just audio-benchmark --host <host> --trials 5 --duration 10
just audio-benchmark --ab --host <host> --trials 5 --duration 10
```

- `--offline` enumerates Core Audio HAL latency components (`Device + Stream + SafetyOffset + BufferFrameSize + AU`), measures default (`512` fr) vs low-latency (`256` fr) AUHAL start/stop and callback jitter, and runs a local WebRTC Opus loopback.
- `--host <host>` authenticates into an ephemeral `UserDefaults` suite (reading `--token` / `--password`, `OVERLOOK_BENCH_*`, `~/.config/overlook-bench.env` / `.env`, or macOS Keychain) and runs the 5-step live KVM trial protocol (Cold Connect, Playback Steady-State, Mic Enable Transition, Duplex Steady-State, Rapid Toggle & Reconnect) with local playout muted.
- `--ab` runs Arm A (`useCustomAudioDeviceForSystemDefault = false`, stock `AudioDeviceMac`) and Arm B (`useCustomAudioDeviceForSystemDefault = true`, lock-free `WebRTCAudioDevice`) sequentially and prints a side-by-side comparison. See [audio-mic-pipeline-audit.md](audio-mic-pipeline-audit.md) for methodology and recorded results.

## Check viewer gestures

1. With a touch screen and a paired trackpad, scroll a remote document horizontally and vertically. Compare a slow slide with a flick. Check **Settings → Mouse → Momentum scrolling** on and off, interrupt a flick with a tap, and switch between two KVMs to verify the preference follows the connection. A physical mouse wheel should stop immediately.
2. Pinch around an off-center target and pan the enlarged view. Verify the document stays still, the cursor hits that target, and no black space appears beyond the video edges. Turn off **Pan when zoomed**, zoom in again, and verify two-finger scrolling reaches the document. Pinch back to fit and check OCR selection alignment.
3. Test the fast and slow hold delays. On iPad compare a three-finger tap with a three-finger hold and drag. On Vision Pro assign the two-hand hold to middle drag. On Mac enable three-finger middle drag where system gestures allow it. Repeat with secondary click mapped to middle on a paired trackpad. Check button release after lifting, cancelling, or leaving the app mid-drag.

## Check the viewer and energy use on an iPad

Use a signed build on a physical iPad and a test KVM. Use disposable text for password tests.

1. Connect locally and over a VPN. Launch another saved KVM through a Shortcut during automatic sign-in. Verify the explicit target wins. Cancel a 2FA prompt and reopen it; the code must be empty.
2. Rotate and resize the viewer. Check pointer alignment at all four video corners, drag, right-click, and scroll over a different pane. Verify View Only blocks keyboard, pointer and touch input.
3. Type quickly with a device keymap, including Return and Backspace. Test hardware and onscreen modifiers, Escape during paste, and switching apps during saved-password entry. Check for dropped, reordered or stuck keys.
4. Test OCR selection, audio routing (including `Stream details` outbound mic bitrate/RTT and `preferredInput` persistence across reconnects), microphone permission and Reconnect Stream. Import and export a file through Files, compare its contents, then cancel an import from a cloud provider.
5. Background the app during sign-in, during streaming and during OCR. Return with Wi-Fi temporarily unavailable. Restore the network and verify video, input and OCR recover without changing machines.
6. Profile a Release build in Instruments with fixed brightness, network and remote content. Compare idle, streaming, statistics open, OCR active and background intervals of equal length. Record CPU, wakeups, network traffic and energy impact. Repeat in Low Power Mode. Verify that closing statistics and OCR stops their polling and that backgrounding stops video, microphone and stream traffic.

## Check the viewer on Apple Vision Pro

Use a signed build (`just vision`) on Apple Vision Pro (visionOS 26+) or run in the visionOS Simulator with a test KVM.

1. Confirm the `VisionAppIcon` layered icon renders cleanly on the Home View with parallax depth and no dark borders.
2. Open **Window Size** from the toolbar at wide and narrow widths. Check the button highlights while open and **Settings → Video → Window Size** shows the same values. With **Dynamic Scaling** on, resize during connection, then switch the source from 16:9 to 4:3. Check that the window fits the video after you let go and follows the aspect change at the chosen width. Turn it off, resize freely, and verify the preference survives relaunch. Try **Fit to Video**, **Compact**, **Desktop**, **Large** and **Cinema**. Window dimensions in points should change without changing the source resolution in pixels.
3. Verify the floating glass `.ornament` toolbar (including narrow compact overflow), toggling the `SpatialVirtualKeyBar` under **Keyboard**, and hiding/restoring chrome via Clean View and its top-trailing **Show Controls** button.
4. Connect locally and over a VPN. In the default **Trackpad** mode, move the remote cursor onto a small target, look elsewhere within the video and pinch. Verify the click stays on the target. Switch to **Direct Touch** and check eye-gaze + pinch (`.indirect`) alignment in all four corners. Verify **Next Pinch Right-Click** auto-disarms, a two-hand pinch-hold right-drags (red ring), and a paired mouse or trackpad supports drag, right-click, and two-finger scroll.
   - Click a small target repeatedly with the trackpad, both stationary and immediately after moving. Each click should release before the next, without starting a drag. With the cursor on that target, pinch just beside it and double-pinch with slight hand drift. Both should stay on target. Pinch a different target to check that the cursor moves. Hold and drag away and back to verify that motion continues through the starting point.
   - Rapidly pinch-click a small target 20 times and confirm each click registers once with no bounce double-click or delayed triple-pinch pause. Double-pinch to double-click, double-pinch-and-hold to drag, and slide with two hands to scroll. Confirm small (`12–20 pt`) pointer moves respond immediately without a `22 pt` deadzone.
   - Hold still past the blue ring over a link. Verify the menu opens without following the link. Test **Copy Screen Text…** on the video, **Paste** into a remote text field, and **Right-Click** on the link. Move as soon as the ring appears and verify a drag starts without opening the menu. Switch apps mid-hold and check for stray input on return.
5. Test a Bluetooth keyboard and the `SpatialVirtualKeyBar` (modifiers, function keys, Ctrl-Alt-Delete). Verify **View Only** blocks keyboard, pointer, and touch input while leaving OCR text selection available.
   - Hold Shift in the viewer, switch to Notes and release Shift. Type in Notes with Overlook visible. Verify only Notes receives the text. Pinch in the video and type again; only the remote should receive the new text, without Shift.
   - Alternate between a Notes text field and the video without closing either window. Pinch once to resume typing, even if **Keyboard** stayed highlighted. Verify the icon pulses for input received by Overlook but not for typing in Notes. Verify Shift-click still works. Choose **Keyboard → Hide** and verify the highlight clears and typing no longer reaches the remote.
   - Disconnect the keyboard while holding a key in Overlook. Verify remote repeat stops. Reconnect while typing in Notes and verify Overlook does not take focus. Repeat with **Keyboard** open and a virtual modifier selected. After a pinch in the video, type and verify no modifier is stuck.
   - With Polish Colemak active on the remote Mac, select **Colemak (PL)** in Overlook. Type and paste `Zażółć gęślą jaźń ĄĆĘŁŃÓŚŹŻ` and check for stuck Option or Shift. Enable **Use a different remote layout** for a QWERTY connection and confirm the override stays with that connection.
6. Confirm mouse move throttling drops to `30 Hz` under Low Power Mode or thermal pressure.
7. Briefly go `.inactive` for less than `5 s` and return to verify the stream stays active; exceed the `5 s` grace or move immediately to `.background` and confirm video, audio, and input suspend and recover cleanly on return.

## Check the viewer on a Mac

- In **Settings → Mouse**, try **Natural scrolling** on and off with a wheel and trackpad. Check both axes with macOS set to the opposite direction. Relaunch to check persistence, then choose **Use System Setting**. Verify that View Only and OCR selection still block remote scrolling.
- Click the video, try ⌘Space in the remote desktop, and press the release shortcut shown in the viewer. Then check that ⌘Space opens the Mac launcher again. Repeat using the built-in keyboard and an external keyboard if available.
- Copy and paste inside a scratch document on the remote. Use **Clipboard → Type Mac Clipboard on Remote** for Mac text, then **Copy Screen Text to Mac…** to select visible text in the opposite direction. Try the second action in **View Only** as well.
- Change a connection’s clipboard shortcut or audio choice, switch input/output devices mid-stream under **Settings → Audio** (verifying immediate hot-swap without dropping video), quit and reopen Overlook, and check that connection again. To test reconnect, interrupt a disposable session and restore its network. A manual **Disconnect** should stop retries.

## Check a personal installer

Run `bash scripts/package-local.sh`. The script checks the app signature and both CPU architectures in the app and embedded WebRTC framework, then verifies the disk image. It prints the DMG path when finished. [Installation instructions](../README.md#build-and-connect)
