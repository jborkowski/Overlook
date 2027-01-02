# GL.iNet Comet (`gl-inet/glkvm`) Low-Latency & Idempotent HID Patch

This directory contains a backward-compatible backend patch and standalone validation suite for `gl-inet/glkvm` (`main`, `kvmd` `4.82`).

> **Overlook works out of the box against stock Comet firmware.** Overlook's client-side fixes are designed to run against unmodified GL.iNet Comet firmware (`<= 1.10.3`). Applying this patch to a Comet device is optional and eliminates remaining server-side HID bounce, queue backlog, reconnect session races, and unsolicited JSON polling traffic.

## Contents

- `glkvm-low-latency-hid.patch` — unified diff against `gl-inet/glkvm` `main` (`kvmd 4.82`):
  - `kvmd/plugins/hid/otg/keyboard.py`: makes `KeyboardProcess.__process_modifier_event` and `__process_key_event` idempotent so duplicate `state=True`/`state=False` events emit zero USB HID reports instead of releasing and re-pressing held keys/modifiers.
  - `kvmd/plugins/hid/otg/mouse.py`: makes `MouseProcess.__process_button_event` idempotent across both primary `mouse` (`/dev/hidg1`) and `mouse_alt` (`/dev/kvmd-hid-mouse-alt`), eliminating extra click transitions on duplicate button-down events.
  - `kvmd/plugins/hid/otg/device.py`: coalesces consecutive `MouseMoveEvent`s in `BaseDeviceProcess.run()` and processes any stopping non-move event (`MouseButtonEvent`, `MouseWheelEvent`, `ClearEvent`) immediately in-loop without re-queueing; coalesces consecutive `MouseRelativeEvent`s only while `abs(sum_x) <= 127` and `abs(sum_y) <= 127` (never clamping or discarding overflow); and skips redundant `os.path.exists()` checks while `self.__fd >= 0`.
  - `kvmd/apps/kvmd/server.py`: tracks HID-active WebSocket sessions (`__hid_wss`, added only when a session sends binary HID frames `1..6` or text HID events) so `_on_ws_opened` and `_on_ws_closed` only clear HID events when no other active HID session remains; honors `?events=0` on `/ws` (and disables broadcasts on `/hid/ws`) to skip `trigger_state()`, `hid_keymaps`, and `_broadcast_ws_event` JSON polling.
- `glkvm-hid-only-v1.10.3.patch` — the subset of the patch above limited to `keyboard.py`, `mouse.py` and `device.py`. This is what runs on RM1PE V1.10.3, whose `server.pyc` diverges from public source. Apply with `git apply glkvm-hid-only-v1.10.3.patch` in a `gl-inet/glkvm` tree.
- `test_glkvm_hid_fixes.py` — standalone `unittest` suite (standard library only) that parses and compiles the patched Python methods directly from `glkvm-low-latency-hid.patch` and exercises every fix.

## Validate Locally

Run the standalone validation suite from the Overlook repository root:

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s contrib/glkvm-hid -p 'test_*.py' -v
```

To also verify `git apply` and `py_compile` against a local `gl-inet/glkvm` checkout:

```bash
git clone --depth 1 https://github.com/gl-inet/glkvm.git /tmp/glkvm
GLKVM_REPO_DIR=/tmp/glkvm PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s contrib/glkvm-hid -p 'test_*.py' -v
rm -rf /tmp/glkvm
```

## Apply to `gl-inet/glkvm`

From a `gl-inet/glkvm` working tree:

```bash
git apply --check /path/to/Overlook/contrib/glkvm-hid/glkvm-low-latency-hid.patch
git apply /path/to/Overlook/contrib/glkvm-hid/glkvm-low-latency-hid.patch
python3 -m py_compile \
  kvmd/plugins/hid/otg/keyboard.py \
  kvmd/plugins/hid/otg/mouse.py \
  kvmd/plugins/hid/otg/device.py \
  kvmd/apps/kvmd/server.py
```

## Deploy to a GL.iNet Comet Device (RM1PE V1.10.3+)

GL.iNet Comet RM1PE firmware (`V1.10.3`, `kvmd 4.82`) ships **sourceless Python 3.12 `.pyc` bytecode** under `/usr/lib/python3.12/site-packages/kvmd/` on the `/userdata/overlay/upper` overlay (no `.py` source files, and no `/usr/libexec/sftp-server` for plain `scp`).

Use the repository `justfile` recipes (positional `host` argument; uses `uv run --python 3.12` and `tar` over SSH, never `rm -R` on `kvmd/`):

```bash
just comet-deploy                                     # defaults to root@glkvm.local
just comet-deploy root@deskkvm.example.ts.net  # Tailscale Comet host 1
just comet-deploy root@labkvm.example.ts.net   # Tailscale Comet host 2
```

What `just comet-deploy` does:
1. Shallow-clones `https://github.com/gl-inet/glkvm.git` into a temporary directory and applies `glkvm-low-latency-hid.patch`.
2. Compiles the 3 HID modules (`keyboard.pyc`, `mouse.pyc`, `device.pyc`) with Python 3.12 (`UNCHECKED_HASH` `.pyc`, `optimize=0`).
3. **Skips `server.pyc` on V1.10.3**: RM1PE V1.10.3 `server.pyc` bytecode diverges from `gl-inet/glkvm` `main` (specifically `__apply_streamer_params`, `__calc_internal_need`, `__enter_adaptive_mode`, `__handle_gl_webrtc_false`, `__stream_controller`, and `__write_bitrate`). Default deployment writes only the 3 HID `.pyc` files; Overlook does not depend on `server.py` changes because it handles `?events=0` optionally and fences reconnects client-side via awaited disconnect + `connectionEpoch`.
4. Compares device `.pyc` bytecode against the patched build and backs up unpatched originals to `/userdata/kvmd-hid-backup/` (persisted on `/userdata`; safe to re-run after firmware updates without overwriting original backups).
5. Streams only the 3 `.pyc` files via `tar` over SSH, restarts `/etc/init.d/S98kvmd restart`, and verifies `kvmd` (`pgrep -f "[/]kvmd"` and `/api/info` HTTP `200`/`401`).

To restore the original 3 HID `.pyc` files from `/userdata/kvmd-hid-backup/`, restart `/etc/init.d/S98kvmd`, and run the health check:

```bash
just comet-rollback
just comet-rollback root@deskkvm.example.ts.net
just comet-rollback root@labkvm.example.ts.net
```

> **Note:** Do not use `gl-inet/glkvm`'s upstream `apply_to_glkvm.sh` against V1.10.3 firmware—it runs `rm -R` on `/usr/lib/python3.12/site-packages/kvmd/*` and uses plain `scp` (which fails without `sftp-server`).

## Scope & Limitations

- **V1.10.3 `server.pyc` skipped**: `server.py`'s `?events=0` and `_on_ws_closed` `__hid_wss` tracking remain validated by `test_glkvm_hid_fixes.py` against upstream `gl-inet/glkvm` `main`, while V1.10.3 devices deploy only `keyboard.pyc`, `mouse.pyc`, and `device.pyc`.
- **Closed-source Comet binaries**: `/usr/bin/gl-pion`, `/usr/bin/webrtc_client`, `/usr/sbin/gl_kvm_gui`, and compiled `/usr/share/kvmd/glweb` are not part of `gl-inet/glkvm` and cannot be modified by this patch.
- **USB hybrid mode**: In `usb_hybrid` mouse mode (`kvmd/plugins/hid/otg/__init__.py`), absolute moves go to `MouseProcess` (`/dev/hidg1`) while button/wheel events go to `mouse_alt` (`/dev/kvmd-hid-mouse-alt`), so ordering between move and button writes remains cross-process at the USB gadget boundary.
