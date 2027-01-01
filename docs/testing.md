# Development checks

Run these commands from the repository root on a Mac with Xcode installed. The project pins WebRTC in `Package.resolved`. The app build uses that package. The standalone Swift tests use local fixtures.

## Build the app

```bash
for configuration in Debug Release; do
  xcodebuild build -project Overlook.xcodeproj -scheme Overlook \
    -configuration "$configuration" -destination 'generic/platform=macOS' \
    -derivedDataPath .build/Development -onlyUsePackageVersionsFromResolvedFile \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO || exit 1
done
```

For iPad, replace `generic/platform=macOS` with `generic/platform=iOS` (device) or `generic/platform=iOS Simulator`. The [Xcode workflow](../.github/workflows/objective-c-xcode.yml) builds Debug and Release for both Mac and iPad devices.

## Run the seventeen Swift suites

Paste the following into Bash. Each test executable prints its result and exits with an error on failure. Binaries go into a new temporary directory.

```bash
(
  set -e
  out="$(mktemp -d)"
  shared=(Overlook/{AppIntents,ATXPower,ConnectSheets,GLKVMClient,KVMDeviceManager,JSONValue,RemoteKeyboardShortcuts}.swift)

  check() {
    local name="$1"
    shift
    xcrun swiftc -swift-version 6 -module-name "${name}Tests" "$@" "Tests/${name}Tests.swift" -o "$out/$name"
    "$out/$name"
  }

  check KeyboardCapture Overlook/{RemoteKeyboardShortcuts,ExclusiveKeyboard}.swift
  check CaptureFrameColor Overlook/CaptureFrame.swift
  check DisplayProfile Overlook/DisplayProfile.swift
  check SessionRecovery Overlook/SessionRecovery.swift
  check PowerProfile Overlook/PowerProfile.swift
  check DeviceSelection "${shared[@]}" Tests/TestCredentials.swift
  check SessionSafety "${shared[@]}" Tests/TestCredentials.swift Overlook/{ExclusiveKeyboard,WebRTCManager,InputManager}.swift
  check SignIn "${shared[@]}"
  check ATXPower "${shared[@]}"
  check ATXClient "${shared[@]}"
  check SystemConfig "${shared[@]}"
  check HardwareConfig "${shared[@]}"
  check KeyboardMapping "${shared[@]}" Overlook/{ExclusiveKeyboard,WebRTCManager,InputManager}.swift
  check RemoteLoginPassword "${shared[@]}" Tests/TestCredentials.swift Overlook/{ExclusiveKeyboard,WebRTCManager,InputManager}.swift
  check VirtualMedia "${shared[@]}" Overlook/VirtualMedia.swift
  check TLSPinning "${shared[@]}"
  check AppIntents "${shared[@]}" Tests/TestCredentials.swift
)
```

The suites cover keyboard capture and clipboard routing, frame color and opacity, display data, reconnect decisions, power profiles, device selection and preferences, 2FA sign-in and saved passwords, ATX state and requests, device and hardware settings saves, keyboard/paste mapping, remote login password typing, virtual-drive transfers, TLS certificate pinning, and App Intents / `overlook://` URL routing. Device tests use isolated preferences and a fake credential store. The session suite holds HID and paste requests in memory to check disconnect and cancellation while the requests are in flight. The sign-in suite answers device requests in memory and opens a local port for the reachability check. The power and media tests use simulated devices and temporary files. All suites run with your KVM disconnected.

## Check the WebRTC-linked suites

After the Debug build above, run the session and Metal renderer suites against the pinned WebRTC framework. `SessionSafety` exercises the real settings getter and connection path (with an invalid signaling URL so no socket opens and no microphone or KVM is needed). `MetalVideoView` compiles `Overlook/VideoShaders.metal` and verifies event-driven rendering, zero-copy `CVPixelBuffer` color conversion, cropping, rotation, and `RTCI420Buffer` upload deduplication on GPU.

```bash
(
  set -e
  out="$(mktemp -d)"
  framework="$PWD/.build/Development/Build/Products/Debug"
  xcrun clang -fobjc-arc -fmodules -Wno-deprecated-declarations -F "$framework" \
    -c Overlook/WebRTCFactoryBuilder.m -o "$out/builder.o"
  xcrun swiftc -swift-version 6 -F "$framework" -Xlinker -rpath -Xlinker "$framework" \
    -Xcc -Wno-deprecated-declarations -import-objc-header Overlook/Overlook-Bridging-Header.h \
    Overlook/{AppIntents,ATXPower,ConnectSheets,GLKVMClient,KVMDeviceManager,JSONValue,RemoteKeyboardShortcuts}.swift \
    Overlook/{CoreAudioDevices,WebRTCAudioDevice,WebRTCManager,ExclusiveKeyboard,InputManager}.swift \
    "$out/builder.o" Tests/{TestCredentials,SessionSafetyTests}.swift -o "$out/SessionSafety"
  "$out/SessionSafety"

  xcrun swiftc -swift-version 6 -F "$framework" -Xlinker -rpath -Xlinker "$framework" \
    Overlook/MetalVideoView.swift Tests/MetalVideoViewTests.swift -o "$out/MetalVideoView"
  "$out/MetalVideoView"
)
```

## Check the viewer and energy use on an iPad

Use a signed build on a physical iPad and a test KVM. Use disposable text for password tests.

1. Connect locally and over a VPN. Launch another saved KVM through a Shortcut during automatic sign-in. Verify the explicit target wins. Cancel a 2FA prompt and reopen it; the code must be empty.
2. Rotate and resize the viewer. Check pointer alignment at all four video corners, drag, right-click, and scroll over a different pane. Verify View Only blocks keyboard, pointer and touch input.
3. Type quickly with a device keymap, including Return and Backspace. Test hardware and onscreen modifiers, Escape during paste, and switching apps during saved-password entry. Check for dropped, reordered or stuck keys.
4. Test OCR selection, audio routing, microphone permission and Reconnect Stream. Import and export a file through Files, compare its contents, then cancel an import from a cloud provider.
5. Background the app during sign-in, during streaming and during OCR. Return with Wi-Fi temporarily unavailable. Restore the network and verify video, input and OCR recover without changing machines.
6. Profile a Release build in Instruments with fixed brightness, network and remote content. Compare idle, streaming, statistics open, OCR active and background intervals of equal length. Record CPU, wakeups, network traffic and energy impact. Repeat in Low Power Mode. Verify that closing statistics and OCR stops their polling and that backgrounding stops video, microphone and stream traffic.

## Check the viewer on a Mac

- Click the video, try ⌘Space in the remote desktop, and press the release shortcut shown in the viewer. Then check that ⌘Space opens the Mac launcher again. Repeat using the built-in keyboard and an external keyboard if available.
- Copy and paste inside a scratch document on the remote. Use **Clipboard → Type Mac Clipboard on Remote** for Mac text, then **Copy Screen Text to Mac…** to select visible text in the opposite direction. Try the second action in **View Only** as well.
- Change a connection’s clipboard shortcut or audio choice, quit and reopen Overlook, and check that connection again. To test reconnect, interrupt a disposable session and restore its network. A manual **Disconnect** should stop retries.

## Check a personal installer

Run `bash scripts/package-local.sh`. The script checks the app signature and both CPU architectures in the app and embedded WebRTC framework, then verifies the disk image. It prints the DMG path when finished. [Installation instructions](../README.md#build-and-connect)
