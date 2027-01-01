# Development checks

Run these commands from the repository root on a Mac with Xcode installed. Overlook's code lives in six local Swift packages under `Packages/`; the app target in `Overlook.xcodeproj` is a thin shell. `OverlookStreaming` pins WebRTC in `Package.resolved`.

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

## Run the Swift package tests

Run all 19 test suites across the four test packages with `just`:

```bash
just test
```

Or run them individually:

```bash
swift test --package-path Packages/OverlookFoundation
swift test --package-path Packages/OverlookDevice
swift test --package-path Packages/OverlookInput
swift test --package-path Packages/OverlookStreaming
```

| Package | Suites | Coverage |
| --- | --- | --- |
| `OverlookFoundation` | 4 | Capture frame color and opacity, display profiles, power profiles, session recovery decisions |
| `OverlookDevice` | 9 | App Intents / `overlook://` URL routing, ATX state and requests, device selection, hardware and system config saves, 2FA sign-in, TLS pinning, virtual-drive transfers |
| `OverlookInput` | 4 | Exclusive keyboard capture and clipboard routing, keyboard/paste mapping, remote login password typing, software keyboard input |
| `OverlookStreaming` | 2 | WebRTC-linked session safety and GPU `MetalVideoView` shader compilation, color conversion, crop, rotation, and `RTCI420Buffer` upload deduplication |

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
