# Overlook

[![Xcode - Build](https://github.com/rcawston/Overlook/actions/workflows/objective-c-xcode.yml/badge.svg)](https://github.com/rcawston/Overlook/actions/workflows/objective-c-xcode.yml)

Overlook is a native Mac, iPad, and Apple Vision Pro remote console for GL.iNet Comet and GLKVM devices. It streams video over WebRTC and sends keyboard and mouse input through the KVM. You can use it over a local network or VPN, even at a login screen or in the BIOS.

On Mac, **click the live video to give the remote computer your keyboard and mouse.** Press **Control + Shift + Escape** (the default) to return to your Mac.

[![Overlook controlling an Omarchy desktop with a green capture frame and the release shortcut in the lower-right corner](docs/images/viewer.png)](docs/images/viewer.png)

## Connect from an iPad

1. Open `Overlook.xcodeproj` in Xcode. Select the **Overlook** scheme and an iPad running **iPadOS 18 or later**. Under **Signing & Capabilities**, select your development team and use a unique bundle identifier if needed. Run the app.
2. Allow Local Network access. In **Settings → Connections**, scan or use **Add Device** to enter an address, then select **Connect**. For a VPN, enter the address directly. Tap **Connections** in the toolbar to switch between saved machines.
3. By default, touch works like a **Trackpad**: slide one finger to move the pointer with acceleration, tap to click, press-and-hold or double-tap-and-drag to drag, tap with two fingers to right-click, tap with three fingers to middle-click, and slide two fingers to scroll. Switch between **Trackpad** and **Direct Touch** from the toolbar menu or **Settings → Mouse**. A hardware mouse or trackpad works too.

Use **Keyboard** for the onscreen keyboard, modifiers, function keys and Ctrl-Alt-Delete. Hardware keyboards send keys while the viewer has control. iPadOS keeps system shortcuts such as **⌘Tab**; use the onscreen modifiers to send those combinations to the remote instead. **View Only** stops remote input.

Use **Virtual Media** to import and export through Files. Choose audio output with the system route picker. When you put Overlook in the background it releases input and closes the stream. Returning reconnects to the same KVM.

## Connect from Apple Vision Pro

1. Open `Overlook.xcodeproj` in Xcode, select the **Overlook** scheme and an Apple Vision Pro running **visionOS 26 or later**, verify signing under **Signing & Capabilities**, and run the app. From the command line you can also run `just vision`.
2. Allow Local Network access. In **Settings → Connections**, scan or use **Add Device** to enter an address, then select **Connect**. **Dynamic Scaling** keeps the window in proportion to the video by default. Open **Window Size** on the floating toolbar or in **Settings → Video** to choose a preset, check the current dimensions, or turn off Dynamic Scaling for free resizing. These controls affect only the Vision Pro window.
3. **Trackpad** is the default. Pinch and move your hand to move the remote cursor with no tap deadzone lag. A single pinch clicks immediately at the cursor (with a `45 ms` bounce guard against accidental double-clicks); two quick pinches double-click, and double-pinch-and-hold drags. Slide with two hands to scroll.
4. Pinch and hold with one hand. Move when the blue ring appears to drag, or keep holding still for **Copy Screen Text…**, **Paste**, and **Right-Click**. Copy lets you select text from the video. **Paste** here or under **Clipboard → Paste** types your Vision Pro clipboard on the remote computer. If a custom keyboard shortcut still asks for permission, look for **Settings → Apps → Overlook → Paste from Other Apps → Allow** on Vision Pro.
5. To click where you look instead, select **Direct Touch** from the toolbar or **Settings → Mouse → Touch Input**. Use **Next Pinch Right-Click** for a single right-click, or hold a two-hand pinch for a **right-drag** (red ring).
6. After switching apps or reconnecting a hardware keyboard, pinch or click in the video to resume remote typing. **Keyboard** highlights when the viewer has local focus and pulses when Overlook receives input. Open it for onscreen modifiers, function keys, and Ctrl-Alt-Delete. Choose **Hide** to release the keyboard.

**View Only** stops remote input while keeping OCR text selection available. Under Low Power Mode or thermal pressure, mouse move updates drop to `30 Hz`. Returning from a brief `.inactive` pause within `5 s` keeps the stream alive before suspending.

### Put a session on the wall

1. Open Overlook on Vision Pro and save a machine in **Connections**.
2. In the **Widgets** app, choose **Overlook → Session Switch → Add Widget**. Drag the widget by its window bar until it snaps to the wall.
3. Pinch and hold the widget, open **More Options**, and choose **Machine**. Add another widget for each machine you want to reach directly.

Pinch the switch to open the session. If that machine is already connected, a pinch disconnects the session and leaves the machine running. Overlook checks the connection when you pinch; the switch itself stays neutral. Only saved machine names and addresses are shared with the widget.

When building with your own team, give both **Overlook** and **SessionWidget** the same App Group. If you change `group.me.thebo.Overlook`, update both `Overlook/Vision.entitlements` and `SessionWidget/SessionMachine.swift`.

## Scroll, zoom and drag

Slide two fingers on the screen or trackpad to scroll the remote computer. Pinch to zoom the local view up to 4×. While zoomed, slide two fingers to pan, or turn off **Settings → Mouse → Pan when zoomed** to keep scrolling remotely. Pinch back to fit.

In **Settings → Mouse**, adjust scroll speed and, on iPad and Vision Pro, pointer speed and hold time. **Momentum scrolling** is saved separately for each connected KVM. Turn it off if a flick scrolls too far on a particular computer.

On Vision Pro, increase **Hold to drag** if the ring appears before you finish clicking. Release before the ring to click, or move after it appears to drag. **Menu delay after ring** adds time before Copy Screen Text, Paste, and Right-Click appear. The defaults are 0.5 seconds to the ring and 1 more second to the menu.

For middle-button dragging:

- **iPad:** Hold three fingers until the purple ring appears, then drag. A quick three-finger tap still middle-clicks.
- **Vision Pro:** Set **Two-hand hold** to **Middle drag**, then pinch and hold with both hands.
- **Mac:** Enable **Three-finger middle drag** and slide three fingers on the trackpad. macOS may reserve this gesture.
- **Paired trackpad or mouse:** Enable **Use secondary click as middle button**, then secondary-click and drag. Turn it off to restore normal right-clicks.

## How exclusive keyboard capture works on Mac

While the colored frame is visible, the remote computer receives your key presses, releases and modifiers. That includes shortcuts macOS usually handles, such as **⌘Space**, **⌘Tab** and **⌘Q**, as well as plain **Escape** when no paste is running. The remote operating system decides what those keys do. The same setup works with your MacBook keyboard or an external keyboard.

The viewer shows your chosen release shortcut. You can also click **Release** or switch away from the viewer to return control to the Mac. In **Settings → Keyboard**, choose a different release shortcut or change the frame’s color and opacity.

By default, **⇧⌘V** types your Mac clipboard on the remote. Press **Escape** to stop a running paste. To turn off the local text-transfer shortcuts, clear them in **Settings → Shortcuts → Clipboard**. Both transfers are still available from the viewer’s Clipboard menu.

## Viewer controls

| Feature | What you can do |
| --- | --- |
| Clipboard shortcuts | Use the remote computer’s usual shortcuts, type local text, or copy visible remote text back using OCR. Each KVM can have its own text-transfer shortcuts. |
| Connections and recovery | Name saved devices, add another KVM during a session, and choose one to connect at launch. Overlook retries an interrupted session with the same device. |
| Audio | Turn remote sound on or off, adjust its volume, and share your microphone from the toolbar. Overlook remembers these choices for each KVM. |
| Displays | Search 13 EDID presets by resolution, refresh rate, or manufacturer. Inspect a preset or custom EDID before applying it, then verify the profile reported by the KVM. |
| Virtual Media | Move files through the KVM’s USB storage or mount a disk image as a read-only CD/DVD on the remote PC. |
| PC power | With a GL-ATXPC board connected, use one click to press Power, restart the PC, or force it off. |

Use **Clean View** to hide the toolbar and title bar. Switch to **View Only** to watch the remote desktop without sending input. You can still select visible text using [on-device OCR](docs/guide.md#copy-and-paste).

## Device trust

Overlook stores session tokens and any password you choose to remember in Keychain. On the first successful HTTPS connection, it remembers the device certificate for that address and port. If the certificate changes, Overlook closes any open session to that address. Verify the fingerprint before trusting a replacement. [Sign-in and certificate pinning](docs/guide.md#certificate-pinning)

## Build and connect on Mac

1. On a Mac running **macOS 14 or later**, download or clone this repository. Open `Overlook.xcodeproj` in Xcode, choose the **Overlook** scheme, and select **Run**. Xcode resolves the pinned WebRTC package.
2. Open **Settings → Connections → Add Device…**, enter the KVM’s address and port, then save and select **Connect**. You can also use **Scan** on the local network. To switch devices, choose a name from **Connections** in the toolbar.
3. Click the remote video to take control. If macOS asks, allow Overlook in **System Settings → Privacy & Security → Accessibility**. Use **Settings → Connections → Connect automatically on launch** to choose or clear the startup KVM.

To build a personal installer for an Apple silicon or Intel Mac, run the following from the repository root with Xcode installed.

```sh
bash scripts/package-local.sh
```

The script verifies the app and embedded framework, then prints the location of the DMG in `.build/`. Open the DMG and drag **Overlook** to **Applications**. The personal build uses ad hoc signing and has no Apple notarization. Replacing an installed copy can prompt macOS to request Accessibility or Keychain approval again. [Overlook releases](https://github.com/rcawston/Overlook/releases)

## Keyboard and clipboard

| Where you want the text | What to use |
| --- | --- |
| Between apps on the remote computer | Use that computer’s normal copy and paste keys while the viewer has control. On the pictured Omarchy setup, Mac **⌘** acts as **Super**, so **⌘C** and **⌘V** use the remote clipboard. |
| From the Mac into the remote app | **⇧⌘V** or **Clipboard → Type Mac Clipboard on Remote**. The KVM types plain text into the focused field. This also works at login screens. |
| From the remote screen onto the Mac | **Clipboard → Copy Screen Text to Mac…**. Select visible text and choose **Copy All**. OCR runs on the Mac and also works in View Only. |

Change or clear either transfer shortcut in **Settings → Shortcuts → Clipboard**. Change the release shortcut in **Settings → Keyboard → Return to this Mac**.

### Cancel a running paste

Press **Escape** without modifiers, or click **Cancel** on the progress bar. The bar appears after a short delay and stays hidden in Clean View, where Escape still works. Cancel stops the active request and skips the remaining text. Text already typed stays on the remote. Overlook never retries a paste automatically.

Switching to View Only, disconnecting, or signing in again also cancels a paste. Reconnecting just the video stream keeps the same session.

## Screenshots

Select an image to view it at full size.

| Connections | Clipboard shortcuts |
| --- | --- |
| [![Connected device panel with Add Device, Rename and the automatic launch switch](docs/images/connections.png)](docs/images/connections.png) | [![Clipboard settings showing ⇧⌘V for typing Mac text and menu-only access for copying screen text](docs/images/clipboard.png)](docs/images/clipboard.png) |

| Display profiles | Virtual Media |
| --- | --- |
| [![Display presets filtered to 2560 with the active GLKVM mode marked and an AOC preset selected](docs/images/display-profiles.png)](docs/images/display-profiles.png) | [![Ready virtual drive with file upload, URL import and Mount USB Drive](docs/images/virtual-media.png)](docs/images/virtual-media.png) |

| Quick Audio | Remote PC power |
| --- | --- |
| [![Remote playback enabled at full volume and microphone sharing off](docs/images/audio.png)](docs/images/audio.png) | [![ATX panel with short power, restart and force-off controls](docs/images/pc-power.png)](docs/images/pc-power.png) |

The pictured configuration is a Mac connected to a GL.iNet KVM displaying an Omarchy desktop. The ATX panel can show power off even while the PC is running. Check the remote screen before using a hardware button.

## Architecture

`Overlook/` is a thin app shell (`OverlookApp.swift`, assets, entitlements, and `Info.plist`) wired to six local Swift packages under `Packages/`:

```text
Overlook/                App entry point, commands, assets, entitlements
Packages/
├── OverlookFoundation/  Core models, profiles, shortcuts, session recovery
├── OverlookOCR/         On-device Vision text recognition
├── OverlookDevice/      GLKVM HTTP client, device store, virtual media, App Intents
├── OverlookInput/       Exclusive keyboard capture, HID mapping, paste runner
├── OverlookStreaming/   WebRTC session, Metal renderer, CoreAudio bridge (stasel/WebRTC 159.0.0 on macOS/iPadOS; LiveKitWebRTC 150.7871.10 on visionOS)
└── OverlookUI/          Shared Mac/iPad/visionOS views, settings, viewer chrome
```

## Guides and development

- Connection setup, keyboard layouts, file sharing, device trust, and troubleshooting. [User guide](docs/guide.md)
- Build verification and Swift test suites (`just test`, plus `SoftwareKeyboardInputTests` on iOS/visionOS). [Development checks](docs/testing.md)
- The Mac, iPad, and Apple Vision Pro Debug and Release build jobs. [Xcode workflow](.github/workflows/objective-c-xcode.yml)

## License

Copyright © 2026 Ross Cawston. Overlook is licensed under the [GNU General Public License v3.0](LICENSE.MD).
