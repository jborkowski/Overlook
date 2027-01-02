# HID Input Duplication, Stuck Keys, and Latency Diagnosis (Overlook + GL.iNet Comet)

This document records the end-to-end root-cause analysis of unintended double-clicks, duplicate or stuck keyboard inputs and modifiers, and elevated pointer/keyboard latency across the Overlook client (`OverlookFoundation`, `OverlookDevice`, `OverlookInput`, `OverlookUI`, `OverlookStreaming`, baseline commit `3ee426f`) and the GL.iNet Comet backend (`gl-inet/glkvm` `main`, commit `3e8dd23`, `kvmd` `4.82`), together with hardware/closed-source verification gaps and physical device validation procedures.

Current status, device state and next steps: [handoff-low-latency-hid.md](handoff-low-latency-hid.md).

---

## 1. End-to-End Input & Transport Architecture

### 1.1 Overlook Client Path
- **visionOS / iOS Pointer & Gesture Ingress (`Packages/OverlookUI/Sources/OverlookUI/Viewer/PadInputView.swift`, `ContentView.swift`)**:
  - `PadInputView` wraps `PadInputContainerView` (a subclass of `PadKeyboardResponder`), hosting `hover` (`UIHoverGestureRecognizer`), `leftTap` (`PinchTapRecognizer` on visionOS, `UITapGestureRecognizer` on iOS), `rightTap`, `middleTap`, `touchMove` (`UIPanGestureRecognizer`), `touchDrag`, `rightDrag` / `middleDrag`, `zoom`, `touchScroll`, `trackpadScroll`, `wheelScroll`, plus raw `touchesBegan` / `touchesMoved` / `touchesEnded` / `touchesCancelled` overrides.
  - Pointer coordinates and trackpad acceleration are tracked by `PadTouchPointerModel` (`Packages/OverlookInput/Sources/OverlookInput/PadTouchPointerModel.swift`, `PadTouchMode.defaultMode = .trackpad`), `PinchAnchor` (`PinchAnchor.swift`, `tolerance = 8`), `ViewerViewport`, and `GestureWheel` (`ViewerGestures.swift`).
- **Keyboard Ingress**:
  - **visionOS / iOS hardware & virtual keyboard**: `PadKeyboardResponder.pressesBegan`/`pressesEnded`/`pressesCancelled` -> `PadInputContainerView.handleHardwareKey(_:isDown:)` -> `InputManager.handleHardwareKey(_:isDown:)` (`KeyboardInput.swift`). Software keys from `PadSoftwareKeyboardResponder` (`insertText`, `deleteBackward`) and `SpatialVirtualKeyBar` (`ContentView.swift`) flow into `InputManager.handleSoftwareText` / `sendSpecialKey` (`SoftwareKeyboardInput.swift`).
  - **macOS**: `ExclusiveKeyboard` (`ExclusiveKeyboard.swift`, `CGEvent.tapCreate` at `.headInsertEventTap` for modifiers and modified chords) and `NSEvent.addLocalMonitorForEvents` (`KeyboardInput.swift`) route to `handleExclusiveKey` / `handleKeyEvent` -> `sendKeyEvent`.
  - **Clipboard & Login Password**: `TextPasteInput.swift` sends bulk clipboard text over HTTP `POST /api/hid/print?keymap=...&limit=0` (500-character chunks via `chunksForRemotePaste`, routing Colemak-PL Option chords through `POST /api/hid/events/send_shortcut`), and types login passwords via `startTypingPassword` -> `sendHIDStroke`.
- **Client Transport (`Packages/OverlookInput`, `Packages/OverlookDevice`, `Packages/OverlookStreaming`)**:
  - `InputManager.transportMode` defaults to `.glkvmWebSocket`. `WebRTCManager.sendInputEvent(_:)` (`Packages/OverlookStreaming/Sources/OverlookStreaming/WebRTC/WebRTCManager.swift`) is an empty no-op stub; Janus (`/janus/ws` with `janus.plugin.ustreamer`) carries video and audio only, not HID DataChannels.
  - `InputManager` normalizes coordinates (`normalizePointInViewToVideo`), maps absolute coordinates to `[-32767, 32767]` (`glkvmAbsolutePoint`), queues pointer moves (`pendingAbsoluteMouseMove`, `pendingRelativeMouseMove`) or serializes transitions through `enqueueHIDTransition`, and sends binary opcodes `0x01..0x05` via `GLKVMClient.WebSocketClient` (`GLKVMClient.swift`) to `/api/ws?stream=1`.

### 1.2 GL.iNet Comet (`gl-inet/glkvm`, `kvmd 4.82`) Path
- **Reverse Proxy (`configs/nginx/nginx.conf.mako`, `configs/nginx/kvmd.ctx-server.conf`)**:
  - `nginx` terminates HTTPS on `:443` with `tcp_nodelay on;` and proxies `/api/ws` -> `/ws` and `/api/hid/*` -> `/hid/*` over `/run/kvmd/kvmd.sock`.
- **WebSocket & Session Lifecycle (`kvmd/apps/kvmd/server.py`, `kvmd/htserver.py`)**:
  - `KvmdServer.__ws_handler` (`server.py`) opens a `WsSession` via `HttpServer._ws_session`, runs `_on_ws_opened`, sends `"loop"`, triggers `trigger_state()` across all 15 subsystems, broadcasts `hid_keymaps`, and enters `HttpServer._ws_loop` (`htserver.py`).
  - `KvmdServer.__hid_ws_handler` (`server.py`, `/hid/ws`) is restricted by `SO_PEERCRED` (`allowed_exe_paths=["/usr/bin/gl-pion"]`) for GL.iNet's closed-source WebRTC relay.
- **HID Dispatch & USB OTG Gadgets (`kvmd/apps/kvmd/api/hid.py`, `kvmd/plugins/hid/__init__.py`, `kvmd/plugins/hid/otg/`)**:
  - `HidApi.__ws_bin_key_handler` (`0x01`), `__ws_bin_mouse_button_handler` (`0x02`), `__ws_bin_mouse_move_handler` (`0x03`), `__ws_bin_mouse_relative_handler` (`0x04`), `__ws_bin_mouse_wheel_handler` (`0x05`), and `__ws_bin_touch_handler` (`0x06`) forward to `BaseHid` -> `otg.Plugin`.
  - `otg.Plugin` (`kvmd/plugins/hid/otg/__init__.py`) enqueues `BaseEvent` objects onto `multiprocessing.Queue`s consumed by `KeyboardProcess` (`/dev/hidg0`), `MouseProcess` (`/dev/hidg1`), optional `mouse_alt` (`/dev/kvmd-hid-mouse-alt`), and `TouchProcess` (`/dev/hidg3`), each inheriting `BaseDeviceProcess` (`kvmd/plugins/hid/otg/device.py`).

---

## 2. Root Causes by Symptom

### (a) Unintended Double-Clicks / Duplicate Mouse Clicks

1. **Dual Left-Click Dispatchers & `suppressedLeftTaps` Race (`PadInputView.swift`, `PadTouchPointerModel.swift`)**
   - `PadInputContainerView` processes primary spatial touch (`Direct` and visionOS `Indirect`) through two independent mechanisms on the same touch stream: `leftTap` (`PinchTapRecognizer` on visionOS, `UITapGestureRecognizer` on iOS) and raw `UIView.touchesBegan`/`touchesEnded` tracking (`singleTapTouch`, `pendingFirstTapCursorPoint`, `singleTapDelivered`, `suppressedLeftTaps`, `doubleTapDragTouch`).
   - When a second touch starts within `doubleTapWindow = 0.30 s` and `doubleTapSlop = 28 pt` (`PadTouchPointerModel.shouldBeginDoubleTapDrag`), `touchesBegan` immediately emits `sendButton(.left, isDown: true)` for `doubleTapDragTouch` before distinguishing a double-tap from a double-tap-drag.
   - If Tap 1's `leftTap` is still pending UIKit's `require(toFail:)` chain (`rightTap`, `middleTap`, `touchDrag`) when Tap 2 begins (`!singleTapDelivered`), `touchesBegan` synthesizes Tap 1 (`down` + `up`), sets `suppressedLeftTaps = 2`, and emits Tap 2 (`down`). If Tap 1's `leftTap` fails (or `singleTapTouch` resets `suppressedLeftTaps = 0`), `leftTap` and `touchesBegan`/`touchesEnded` drift out of sync, producing extra clicks or swallowing subsequent taps.
   - On visionOS hand tracking, a brief pinch micro-bounce (`< 45 ms` re-pinch during finger release) satisfies `shouldBeginDoubleTapDrag` inside `touchesBegan`, turning a single pinch into an unintended double-click/drag.

2. **`indirectPointer` Empty `buttonMask` Phantom Click (`PadInputView.swift`)**
   - In `PadInputContainerView.touchesBegan`, the pointer branch runs:
     ```swift
     if let mask = event?.buttonMask, !mask.isEmpty {
         reconcilePointerButtons(mask, at: point)
     } else if isStarting {
         reconcilePointerButtons(.primary, at: point)
     }
     ```
     Whenever a `UITouch.TouchType.indirectPointer` touch begins with an empty `buttonMask`, Overlook fabricates a `.left` button press.

3. **Zero-Dwell Tap Emission & Lack of Client Button Idempotency (`PadInputView.swift`, `MouseInput.swift`)**
   - `PadInputContainerView.handleTap` emits `sendButton(button, isDown: true)` and `sendButton(button, isDown: false)` synchronously back-to-back (`0 ms` dwell).
   - `InputManager.sendMouseButtonEvent` (`MouseInput.swift`) overwrites `heldMouseButtons[event.button] = event.position` without checking whether `event.button` is already held, forwarding duplicate `isDown: true` frames to the KVM.

4. **Non-Idempotent `MouseProcess.__process_button_event` & `usb_hybrid` Split (`kvmd/plugins/hid/otg/mouse.py`, `__init__.py`)**
   - In `MouseProcess.__process_button_event` (`mouse.py:122-129`), receiving `state=True` while `event.code & self.__pressed_buttons` is already set explicitly clears the bit and yields a button-up HID report before re-setting the bit and yielding a button-down HID report:
     ```python
     if event.code & self.__pressed_buttons:
         self.__pressed_buttons &= ~event.code
         yield self.__make_report()
     if event.state:
         self.__pressed_buttons |= event.code
         yield self.__make_report()
     ```
     Any duplicate `state=True` frame therefore produces an extra click (`up` + `down`) on the target host.
   - In `usb_hybrid` mode (`kvmd/plugins/hid/otg/__init__.py:396-425`), absolute moves go to `MouseProcess` (`/dev/hidg1`) while button/wheel events go to `mouse_alt` (`/dev/kvmd-hid-mouse-alt`), so ordering between move and button reports is unserialized across two separate OS processes.

---

### (b) Duplicate or Stuck Keyboard Inputs & Modifiers

1. **Missing Client Key Deduplication, Forwarded macOS `isARepeat`, & `KeyboardRelease` Bug (`KeyboardInput.swift`, `ExclusiveKeyboard.swift`)**
   - `InputManager.trackKeyDown(_:hidKey:)` (`KeyboardInput.swift`) returns the existing HID key name if `keyCode` is already in `heldRemoteHIDKeys`, and `sendKeyEvent` still transmits `ws.sendHidKey(key: key, state: true)` on every duplicate `keyDown`.
   - On macOS, neither `handleKeyEvent` nor `handleExclusiveKey` suppresses `event.isARepeat == true` on `keyDown` (unlike `kvmd`'s own web UI in `web/share/js/keypad.js:92`, which returns early on `if (ev.repeat)`). Repeated `keyDown` frames are sent over WebSocket while the key is held.
   - `KeyboardRelease.action` (`ExclusiveKeyboard.swift:238`) returns `.send(flags.contains(flag) && !wasHeld)` on `flagsChanged`, which emits `.send(false)` even when `!flags.contains(flag) && !wasHeld` (an untracked modifier release).

2. **Non-Idempotent `KeyboardProcess.__process_modifier_event` & `__process_key_event` (`kvmd/plugins/hid/otg/keyboard.py`)**
   - Both `__process_modifier_event` (`keyboard.py:100-108`) and `__process_key_event` (`keyboard.py:110-122`) mirror `MouseProcess`: if `event.modifier` is already in `self.__pressed_modifiers` or `event.key` is already in `self.__pressed_keys`, they yield a report releasing the key/modifier first, and then (when `event.state == True`) yield a second report pressing it again.
   - Combined with forwarded `isARepeat` or duplicate client `keyDown` frames, every duplicate press causes a physical key-up + key-down bounce on the target host (producing duplicate characters or breaking modifier-held shortcuts and drags).

3. **Stuck/Desynced Keys on Responder Resign & visionOS Virtual Modifiers (`PadInputView.swift`, `KeyboardInput.swift`)**
   - `PadInputContainerView` maintains `heldKeys: [UIKey]` separately from `InputManager.hardwareKeys` / `heldKeyCodes`.
   - When `isKeyboardCaptureEnabled` becomes `false` (or `showsKeyboard` toggles), `resignKeyboard()` triggers `PadKeyboardResponder.resignFirstResponder()` -> `releaseHardwareKeys()` -> `PadInputContainerView.handleHardwareKey(key, isDown: false)`. Because `PadInputContainerView.handleHardwareKey` begins with `guard canReceiveKeyboard`, and `InputManager.handleHardwareKey` begins with `guard isKeyboardCaptureEnabled, canControlVideo`, **key-up events are silently dropped whenever capture or video readiness has just turned `false`**, leaving keys stuck in `heldKeys` or on the remote host.
   - On visionOS, `PadInputContainerView.handleHardwareKey` intercepts `isDown` when `softwareKeyboard.takePendingModifiers()` is non-empty and calls `inputManager.sendSpecialKey(key.keyCode, modifiers: ...)` without recording `key` in `heldKeys` or `hardwareKeys`. `enqueueSoftwareInput` (`SoftwareKeyboardInput.swift`) then runs `releaseTrackedInput()` asynchronously, releasing held hardware modifiers mid-chord, and physical key release is ignored because the key was never tracked.

4. **Malformed `finish` Frame in `GLKVMClient` & 0 ms Software Key Taps (`GLKVMClient.swift`, `SoftwareKeyboardInput.swift`, `KeyboardInput.swift`)**
   - `GLKVMClient.WebSocketClient.sendHidKey(key:state:finish:)` (`GLKVMClient.swift`) leaves bit `0x02` (`finish`) unset on the primary binary frame and instead sends a second frame `Data([0x01, 0x00])` (empty key name), which `HidApi.__ws_bin_key_handler` (`hid.py:221`) rejects in `valid_hid_key("")` and drops.
   - `sendSoftwareStrokes` (`SoftwareKeyboardInput.swift`), `sendHIDChord` (`KeyboardInput.swift`), and `sendHIDStroke` (`TextPasteInput.swift`) emit key press and key release back-to-back with `0 ms` dwell; as noted in `kvmd/plugins/hid/__init__.py:155` (`BaseHid.send_key_events`), USB HID polling intervals are typically `8–10 ms`, so zero-dwell taps risk missed or coalesced states depending on host/gadget polling.

5. **`_on_ws_opened` / `_on_ws_closed` Cross-Session Clear Race & Reconnect Ordering (`InputManager.swift`, `kvmd/apps/kvmd/server.py`)**
   - `InputManager.disconnectGLKVMWebSocket()` clears `glkvmWebSocketClient = nil` and disconnects the old socket inside an **unawaited** `Task`, while callers (`setGLKVMClient`, `setTransportMode`, `reconnectGLKVMWebSocket`) immediately open a replacement socket.
   - On the server, `KvmdServer._on_ws_opened` (`server.py:656`) and `_on_ws_closed` (`server.py:663`) unconditionally call `self.__hid.clear_events()` for *every* WebSocket session—including passive web-UI observers and old sockets delayed by `rtty` TCP teardown (explicitly noted in `server.py:664`). A slow-closing prior socket or passive observer closing/opening wipes keys currently held on the active HID session.
   - Conversely, if visionOS system gestures or gaze overlays swallow `pressesEnded` before `UIScene.willDeactivateNotification` fires, no readiness-transition watchdog releases held keys on `canControlVideo` transitions (`true -> false`).

---

### (c) Elevated End-to-End Input Latency

1. **22 pt `PinchTapRecognizer` Deadzone Blocking `touchMove` (`PadInputView.swift`)**
   - `touchMove.require(toFail: leftTap)` (`PadInputView.swift:300`) prevents `touchMove` (`UIPanGestureRecognizer`) from beginning until `PinchTapRecognizer` exceeds `allowableMovement = 22 pt` (`PadInputView.swift:117`). Small intentional pointer moves are delayed behind tap failure and sub-22 pt drags collapse into clicks.

2. **Per-Event `@MainActor` `Task` Allocation & RTT-Coupled Move Pacing (`InputManager.swift`, `MouseInput.swift`)**
   - `InputManager.enqueueHIDTransition` (`InputManager.swift:456`) allocates a new `@MainActor Task` for every key, button, scroll, and move batch, awaits `previous?.value`, hops to `actor GLKVMClient.WebSocketClient`, awaits `URLSessionWebSocketTask.send`, and hops back to `@MainActor`.
   - `startMouseMoveSender()` (`MouseInput.swift:108`) awaits `self.enqueueHIDTransition { ... }.value` *before* `Task.sleep(nanoseconds: mouseMoveSendIntervalNs)` (`8.33 ms`), stretching effective move periods to `send_RTT + 8.33 ms` and queuing moves behind actor scheduling.

3. **`URLSessionWebSocketTask` Lacks `TCP_NODELAY` & Pipelined Non-Blocking Enqueue (`GLKVMClient.swift`)**
   - `GLKVMClient.WebSocketClient` uses `URLSessionWebSocketTask`, which does not expose `TCP_NODELAY` (`NWProtocolTCP.Options.noDelay = true`), risking Nagle/delayed-ACK stalls on small `3–12` byte HID frames (even though `kvmd`'s `nginx` enables `tcp_nodelay on;`), and serializes every single send behind `await task.send(...)`.

4. **Unsolicited JSON State Polling on HID-Only `/api/ws?stream=1` (`kvmd/apps/kvmd/server.py`, `kvmd/htserver.py`)**
   - Overlook opens `/api/ws?stream=1` with `decodeEvents: false`, discarding all incoming JSON text frames. Nonetheless, `KvmdServer.__ws_handler` runs `trigger_state()` across all 15 subsystems plus `get_keymaps()`, and `HttpServer._broadcast_ws_event` (`htserver.py:489`) serializes and transmits every subsystem poll event (`streamer`, `hid`, `info`, `ocr`, etc.) onto the same WebSocket stream.

5. **Unbounded `MouseMoveEvent` Queue & Redundant `stat` Syscalls (`kvmd/plugins/hid/otg/device.py`)**
   - Unlike `aiomulti.queue_get_last_sync` (`kvmd/aiomulti.py:43`), `BaseDeviceProcess.run()` (`device.py:88-128`) dequeues `self.__events_queue` one event at a time. Under a burst of `MouseMoveEvent`s, every stale move is written sequentially to `/dev/hidg1`, delaying any subsequent `MouseButtonEvent` or `MouseWheelEvent` behind the entire move backlog.
   - `BaseDeviceProcess.__ensure_device()` (`device.py:257-311`) also runs `os.path.exists(self.__device_path)` on every loop iteration (twice when `self.__fd < 0`) even when `self.__fd >= 0` is already open.

---

## 3. Remediation Summary

- **Overlook (`M1`–`M3`, `SPEC.md` §4.1–§4.3)**:
  - **`M1` (`OverlookFoundation`, `OverlookDevice`)**: `NWConnection` WebSocket transport with `TCP_NODELAY`, `TLSPinning` leaf-DER parity (retaining `URLSessionWebSocketTask` fallback when custom `URLProtocol` subclasses are registered), a single FIFO ordered non-blocking send queue inside `WebSocketClient`, `0x02` `finish` bitmask fix, `?events=0` query param when `decodeEvents == false`, and dispatch-to-wire latency telemetry.
  - **`M2` (`OverlookInput`)**: Monotonic `connectionEpoch` fencing, awaited old-socket teardown on reconnect, client-side key/button idempotency, macOS `isARepeat` suppression, `ExclusiveKeyboard` untracked release fix, `25 ms` atomic tap dwell (`sendVideoMouseTap`, `sendSoftwareStrokes`, `sendHIDChord`, `sendHIDStroke`), deadline-paced move sender, readiness-transition held-input watchdog, and `SpatialClickStateMachine` (refractory bounce suppression, deferred double-tap-drag disambiguation, reduced movement threshold).
  - **`M3` (`OverlookUI`)**: Unify `PadInputContainerView` primary spatial clicks around `SpatialClickStateMachine` (removing `suppressedLeftTaps` and the `22 pt` `touchMove.require(toFail: leftTap)` deadzone), remove the empty-`buttonMask` `.primary` fallback for `indirectPointer`, release held keys unconditionally on `resignFirstResponder()`, and track visionOS `extraModifiers` alongside physical keys.
- **GL.iNet Comet (`M4`, `contrib/glkvm-hid/`)**:
  - Backward-compatible patch `contrib/glkvm-hid/glkvm-low-latency-hid.patch` against `gl-inet/glkvm` `main` (`kvmd 4.82`) making `KeyboardProcess` and `MouseProcess` idempotent, coalescing `MouseMoveEvent`s and non-overflowing `MouseRelativeEvent`s in `BaseDeviceProcess.run()` with in-loop stopping-event execution and `os.path.exists` caching while `fd >= 0`, tracking `__hid_wss` for `_on_ws_opened`/`_on_ws_closed`, and honoring `?events=0` on `/ws` (plus disabling broadcasts on `/hid/ws`).
  - **RM1PE V1.10.3 On-Device Packaging & `server.pyc` Divergence**: Comet RM1PE V1.10.3 ships sourceless Python 3.12.5 `.pyc` files under `/usr/lib/python3.12/site-packages/kvmd/` on `/userdata/overlay/upper` (without `/usr/libexec/sftp-server`, restarted via `/etc/init.d/S98kvmd restart`). Device `server.pyc` bytecode on V1.10.3 diverges from `gl-inet/glkvm` `main` (`__apply_streamer_params`, `__calc_internal_need`, `__enter_adaptive_mode`, `__handle_gl_webrtc_false`, `__stream_controller`, `__write_bitrate`), so `just comet-deploy` deploys only the 3 HID `.pyc` files (`keyboard.pyc`, `mouse.pyc`, `device.pyc`, backed up to `/userdata/kvmd-hid-backup/`) via `tar` over SSH and skips `server.pyc`. Overlook remains 100% compatible with both stock Comet firmware (`<= 1.10.3`) and V1.10.3 with the 3 HID `.pyc` patches, as Overlook treats `?events=0` as optional and fences reconnects client-side via awaited disconnect + `connectionEpoch`.

---

## 4. Verification Gaps (Closed-Source & Hardware Boundaries)

The following components and behaviors cannot be executed or inspected in the local macOS test environment and require a visionOS/iOS Simulator runtime or physical Apple Vision Pro + GL.iNet Comet hardware:

1. **visionOS / iOS Simulator Execution**:
   - On hosts where `xcrun simctl list runtimes` has no installed visionOS/iOS simulator runtimes, `xcodebuild build-for-testing -destination 'generic/platform=visionOS Simulator'` (and `generic/platform=iOS Simulator`) verifies UIKit/visionOS compilation of `OverlookInput` (`SoftwareKeyboardInputTests`) and `OverlookUI` (`PadInputViewGestureTests`), while live UIKit test execution requires either installing a simulator runtime or running on paired hardware.
2. **Apple Vision Pro Pinch Biomechanics (`UITouch.TouchType.indirect`)**:
   - Real eye-gaze + hand-pinch micro-bounce timing and finger-closure drift relative to the `45 ms` bounce refractory window, `8 pt` `PinchAnchor.tolerance`, `12 pt` movement onset threshold, and `120 ms` double-tap-drag hold delay can only be tuned and confirmed with physical hand tracking.
3. **Closed-Source GL.iNet Comet Binaries**:
   - The following binaries present on GL.iNet Comet firmware are closed-source and absent from `gl-inet/glkvm`:
     - `/usr/bin/gl-pion` (FEC WebRTC DataChannel relay connected to `/hid/ws`)
     - `/usr/bin/webrtc_client` (adaptive WebRTC Native mode video/audio binary)
     - `/usr/sbin/gl_kvm_gui` (device LCD/GUI daemon signaled via `SIGUSR1` on WS open/close)
     - Compiled web bundle under `/usr/share/kvmd/glweb`
   - Note: Overlook does not use `/usr/bin/gl-pion` or `/usr/bin/webrtc_client` for HID; Overlook sends HID directly over `/api/ws`.
4. **Physical USB OTG Gadget Polling & `rtty` Cloud Relay**:
   - Real kernel `f_hid` endpoints (`/dev/hidg0`, `/dev/hidg1`, `/dev/kvmd-hid-mouse-alt`, `/dev/hidg3`), target OS (`macOS` / `Windows` / `Linux`) USB polling intervals (`8–10 ms`), `usb_hybrid` cross-process move/button ordering, and `rtty` cloud proxy half-open TCP close delays require physical Comet hardware connected to a real host target.

---

## 5. Hardware Validation Procedure (Apple Vision Pro + GL.iNet Comet)

Follow the existing device checklist in `docs/testing.md` ("Check the viewer on Apple Vision Pro" and "Check the viewer on a Mac") together with these targeted HID checks:

1. **Baseline Check Against Stock Comet Firmware (`<= 1.10.3`)**:
   - Deploy Overlook to Apple Vision Pro (`just vision`) and connect to an unmodified GL.iNet Comet (both LAN and Tailscale/VPN).
   - **Click & Double-Tap Accuracy**:
     - In **Trackpad** mode, rapidly pinch-click a small UI target 20 times in succession, then move cursor + immediately pinch-click; verify each click registers once without unintended double-clicks or accidental drag-locks.
     - Perform intentional fast double-clicks (open a Finder folder / select a word) and double-pinch-and-hold drags; verify clean double-click vs. intentional drag (`blue` hold ring) with no triple-clicks.
     - Verify rapid small (`12–20 pt`) pointer adjustments respond immediately without a `22 pt` deadzone stall.
     - With a paired Bluetooth trackpad/mouse, hover and click without pressing a button; verify no phantom left-clicks occur when pointer touches begin with empty `buttonMask`.
   - **Keyboard, Modifiers & Focus Transitions**:
     - Hold keys (`a`, `Shift`, `Command`, `Option`) on a paired Bluetooth keyboard for `> 1 s`: verify target OS repeats smoothly without client bounce, and releasing updates cleanly.
     - Press `SpatialVirtualKeyBar` modifiers (`Shift`/`Option`/`Command`) + hardware key, toggle the software keyboard bar mid-session, and dismiss/background Overlook (`> 5 s` or Vision Pro Home gesture) while holding a key: verify zero stuck keys or stuck modifiers on the target host.
     - With Polish Colemak active (`Colemak (PL)`), type and paste `Zażółć gęślą jaźń ĄĆĘŁŃÓŚŹŻ` and verify no stuck `Option`/`Shift`.
   - **Reconnect Race**:
     - Trigger **Reconnect Stream** (and toggle **Stream** off/on) immediately before and during key/click input; verify no lost clicks or stale session clears.

2. **Patched Comet Validation (`contrib/glkvm-hid/glkvm-low-latency-hid.patch`)**:
   - Observed deployment status: `root@deskkvm.example.ts.net` (RM1PE V1.10.3) has the 3 HID `.pyc` files (`keyboard.pyc`, `mouse.pyc`, `device.pyc`) deployed cleanly with original backups under `/userdata/kvmd-hid-backup/`, `/etc/init.d/S98kvmd` restarted, and `/api/info` healthy (`HTTP 401`; `Missing HID-touch device: /dev/hidg3` in logs is benign because only `hidg0-2` exist on RM1PE); `root@labkvm.example.ts.net` (RM1PE V1.10.3, byte-identical stock `.pyc` files) received the same 3 files with the same backup path and the same clean restart.
   - Deploy or roll back on either Comet host using positional `just` arguments (`just comet-deploy root@deskkvm.example.ts.net`, `just comet-deploy root@labkvm.example.ts.net`, `just comet-rollback root@deskkvm.example.ts.net`, `just comet-rollback root@labkvm.example.ts.net`) per `contrib/glkvm-hid/README.md`.
   - Verify `/var/log/kvmd.log` shows clean startup (`S98kvmd`) and Overlook connects cleanly.
   - Note: because `server.pyc` is skipped on V1.10.3, server-side `?events=0` filtering and `__hid_wss` isolation are verified against upstream `gl-inet/glkvm` `main` in `test_glkvm_hid_fixes.py`, while V1.10.3 devices rely on Overlook's client-side awaited disconnect + `connectionEpoch` fencing during reconnects.
   - Perform fast 120 Hz circular pointer sweeps immediately followed by a left click: verify the click lands at the final cursor coordinates with zero backlog lag.
   - Test with both `usb` (absolute) and `usb_rel` (relative) mouse modes on the Comet (and note any residual cross-process move/click ordering if `usb_hybrid` is enabled).

---

## 6. On-Device Findings (RM1PE V1.10.3, 2027-01-02)

Observed on two RM1PE units running firmware V1.10.3 (`kvmd 4.82`, Python 3.12.5):

- **Source parity**: Compiling `gl-inet/glkvm` `main` (1.10.0) with Python 3.12 produces bytecode identical to the device's `keyboard.pyc`, `mouse.pyc` and `device.pyc`; only `server.pyc` diverges. Patching the three HID modules from public source is therefore safe on V1.10.3, while `server.py` is not.
- **Deployment state**: Both units run the patched HID `.pyc` files. Stock files are kept in `/userdata/kvmd-hid-backup/`, which survives reboots because `/` is an overlay on `/userdata/overlay/upper`. A firmware update is expected to replace the patched files.
- **Network**: Mac to Comet RTT over a direct Tailscale path averaged `3.0 ms` and `5.1 ms` (max `7 ms` and `22 ms`), so the network contributes only a few milliseconds of the perceived latency.
- **Keymap**: The device keymap (`kvmd.keyboard.mappings.WEB_TO_EVDEV`, 115 keys) includes `F1`–`F12` and `F20` only; `F13`–`F19` and `F21`–`F24` are dropped silently. Clients and test harnesses must not rely on them.
- **Wire format**: JSON `{"event_type": "key"}` frames on `/api/ws` produced no HID reports; only binary `0x01` key frames reach `/dev/hidg0`. Overlook already uses the binary format.
- **Session open**: Opening a `/api/ws` session writes an all-zero keyboard report, which releases any key held by another session. This is the same clear-on-open behavior that client-side reconnect fencing guards against.
- **Open measurement**: On-device WebSocket-to-`/dev/hidg*` latency (strace `write` timestamps versus send timestamps, before and after the HID patch) still needs a mapped, harmless test key such as `ScrollLock` or `Pause`.
