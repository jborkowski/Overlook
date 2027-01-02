# Handoff: Low-Latency HID (Duplicate Clicks, Stuck Keys, Latency)

Branch `debug-low-latency-hid`, based on `origin/main` (`1b4a0f9`). Not pushed.

| Commit | Summary |
| --- | --- |
| `3ee426f` | Momentum scrolling, pinch zoom and configurable drag gestures (pre-existing on branch) |
| `fa98f40` | Fix duplicate clicks, stuck keys and input latency with GL.iNet Comet |
| `3fdcff7` | Add HID-only Comet patch matching the V1.10.3 deployment |

Root-cause analysis: [hid-latency-diagnosis.md](hid-latency-diagnosis.md). Comet patch details: [contrib/glkvm-hid/README.md](../contrib/glkvm-hid/README.md).

## Status

- Overlook fixes are implemented and unit-tested. They work against stock Comet firmware.
- Comet HID patch is deployed on both user devices (Comet host 1, Comet host 2).
- Not yet validated by hand on Apple Vision Pro.

## What Changed

### Overlook

| Area | Files | Change |
| --- | --- | --- |
| Transport | `OverlookFoundation/InputTransport.swift`, `OverlookDevice/Client/GLKVMClient.swift` | `NWConnection` WebSocket with `TCP_NODELAY` and the same TLS pinning; one ordered non-blocking send queue; `finish` sent as flag bit `0x02` instead of a malformed second frame; `?events=0` when events are not decoded; dispatch-to-wire metrics |
| Input state | `OverlookInput/InputManager/*.swift`, `ExclusiveKeyboard.swift` | Key and button idempotency (no duplicate down/up); macOS `isARepeat` dropped; unconditional key-up on focus or capture loss; `connectionEpoch` fencing plus awaited old-socket teardown (`150 ms` bound) on reconnect; `25 ms` tap dwell; paced move sender; held-input watchdog |
| Touch/pinch | `OverlookInput/PadTouchPointerModel.swift`, `OverlookUI/Viewer/PadInputView.swift` | Single click path via `SpatialClickStateMachine`: `45 ms` pinch-bounce guard, deferred double-tap-drag, `12 pt` (indirect) / `8 pt` (direct) move onset; removed `22 pt` `touchMove` deadzone and empty-`buttonMask` click synthesis; `extraModifiers` tracked and released |
| Tests | `WebSocketHIDTransportTests`, `InputDeduplicationAndLatencyTests`, `PadInputViewGestureTests` | Dedup, epoch, watchdog, click state machine, transport ordering |

### GL.iNet Comet (`contrib/glkvm-hid/`)

- `glkvm-low-latency-hid.patch`: full patch against `gl-inet/glkvm` `main` (`keyboard.py`, `mouse.py`, `device.py`, `server.py`). Use this one for upstream PRs.
- `glkvm-hid-only-v1.10.3.patch`: HID modules only. This is what runs on the devices.
- `test_glkvm_hid_fixes.py`: standard-library tests for the patch.
- `just comet-deploy <host>` / `just comet-rollback <host>`: build patched `.pyc` with Python 3.12, back up, copy via `tar` over SSH, restart `S98kvmd`, health-check.

## Comet Device State

| Host | Firmware | State | Backup |
| --- | --- | --- | --- |
| `root@deskkvm.example.ts.net` | RM1PE V1.10.3, `kvmd 4.82`, Python 3.12.5 | Patched `keyboard.pyc`, `mouse.pyc`, `device.pyc` | `/userdata/kvmd-hid-backup/` |
| `root@labkvm.example.ts.net` | same, byte-identical stock files | same | same |

Both were deployed by hand with the same steps the recipe uses. `server.pyc` was left stock on both.

Manual rollback on a device:

```bash
cp -a /userdata/kvmd-hid-backup/*.pyc /usr/lib/python3.12/site-packages/kvmd/plugins/hid/otg/
/etc/init.d/S98kvmd restart
```

A firmware update is expected to overwrite the patched files; re-run `just comet-deploy <host>` afterwards if the update does not include an equivalent fix.

## Verification

| Check | Result |
| --- | --- |
| `just test` | 76/76 passed, 27 suites |
| `swift test -c release` | `OverlookDevice` 22/22, `OverlookInput` 32/32 |
| `xcodebuild` visionOS and iOS Simulator | 5/5 builds |
| `python3 -m unittest discover -s contrib/glkvm-hid -p 'test_*.py'` | 12 passed, 1 skipped (needs `GLKVM_REPO_DIR`) |
| Loopback benchmark, 120 Hz hover move | P95 `33.2 ms -> 1.7 ms`, P99 `39.0 ms -> 12.6 ms` |
| Loopback benchmark, paced dispatch | P50 `111 µs -> 37 µs` |
| Mac to Comet RTT (Tailscale, direct) | avg `3.0 ms` / `5.1 ms` |
| Both devices after patch | single `kvmd` main, HID workers started, `/api/info` 401 (healthy) |

## Gotchas

- The device ships sourceless `.pyc` only; no `.py` files exist on it.
- `server.pyc` on V1.10.3 differs from public source in streamer/WebRTC methods. Do not deploy `server.py` from `gl-inet/glkvm` to V1.10.3.
- No `sftp-server` on the device, so plain `scp` fails; the recipe uses `tar` over SSH.
- Init script is `/etc/init.d/S98kvmd`. `Stopping kvmd: FAIL` during restart is harmless; the start succeeds.
- `just` arguments are positional: `just comet-deploy root@host`, not `host=root@host`.
- SSH prompts for the web admin password; use `ssh-copy-id` for key login.
- Keymap has `F1`–`F12` and `F20` only. `F24` and other extended F-keys are dropped silently.
- Only binary `0x01` key frames reach `/dev/hidg0`; JSON key frames are ignored.
- Opening a `/api/ws` session writes an all-zero keyboard report (releases keys of other sessions).
- `Missing HID-touch device: /dev/hidg3` in `kvmd.log` is benign; only `hidg0`–`hidg2` exist.

## Next Steps

1. Validate on Apple Vision Pro with `just vision` using the checklist in [hid-latency-diagnosis.md §5](hid-latency-diagnosis.md#5-hardware-validation-procedure-apple-vision-pro--glinet-comet).
2. Install a visionOS/iOS simulator runtime and run `PadInputViewGestureTests` and `SoftwareKeyboardInputTests` (compile-verified only).
3. Measure on-device WebSocket-to-`/dev/hidg*` latency with `strace -ttt` on `kvmd/hid-keyboard`, using a mapped harmless key (`ScrollLock` or `Pause`).
4. `just comet-deploy` has not been run end-to-end against a device; the devices were patched by hand with equivalent steps.
5. Open upstream PRs with `glkvm-low-latency-hid.patch` to `gl-inet/glkvm`, and the keyboard/mouse idempotency part to PiKVM `kvmd`.
6. Push the branch and open a PR.
