"""Standalone validation suite for contrib/glkvm-hid/glkvm-low-latency-hid.patch.

Parses the unified diff directly so every test compiles and exercises the exact
patched Python code without requiring aiohttp, evdev, or a full glkvm checkout.
If GLKVM_REPO_DIR is set, also verifies `git apply --check` and py_compile
against that checkout.
"""

from __future__ import annotations

import ast
import asyncio
import dataclasses
import inspect
import os
import queue
import shutil
import subprocess
import tempfile
import textwrap
import types
import unittest
from pathlib import Path
from typing import Any, Callable, Generator
from unittest import mock


PATCH_PATH = Path(__file__).resolve().parent / "glkvm-low-latency-hid.patch"

EXPECTED_FILES = {
    "kvmd/apps/kvmd/server.py",
    "kvmd/plugins/hid/otg/device.py",
    "kvmd/plugins/hid/otg/keyboard.py",
    "kvmd/plugins/hid/otg/mouse.py",
}


def parse_patch_hunks(patch_text: str) -> dict[str, list[list[str]]]:
    files: dict[str, list[list[str]]] = {}
    cur_file: str | None = None
    cur_hunk: list[str] | None = None
    for line in patch_text.splitlines():
        if line.startswith("diff --git "):
            cur_file = None
            cur_hunk = None
        elif line.startswith("+++ b/"):
            cur_file = line[6:]
            files[cur_file] = []
        elif line.startswith("@@ ") and cur_file is not None:
            cur_hunk = []
            files[cur_file].append(cur_hunk)
        elif cur_hunk is not None:
            if line.startswith("-") and not line.startswith("---"):
                continue
            if line.startswith(("+", " ")):
                cur_hunk.append(line[1:])
    return files


def extract_indented_def(lines: list[str], def_prefix: str, *, dedent: bool = True) -> str:
    """Extract a method definition starting with `def_prefix` from patched lines."""
    start = None
    for idx, line in enumerate(lines):
        if line.lstrip().startswith(def_prefix) and line.startswith("    "):
            start = idx
            break
    if start is None:
        raise AssertionError(f"Could not find {def_prefix!r} in patch hunk")

    indent = len(lines[start]) - len(lines[start].lstrip())
    collected = [lines[start]]
    for line in lines[start + 1 :]:
        if line.strip() == "":
            collected.append(line)
            continue
        cur_indent = len(line) - len(line.lstrip())
        if cur_indent <= indent:
            break
        collected.append(line)
    while collected and collected[-1].strip() == "":
        collected.pop()
    raw = "\n".join(collected)
    return textwrap.dedent(raw) if dedent else raw


def bind_method(cls: type, src: str, namespace: dict[str, Any]) -> None:
    ns = dict(namespace)
    code = compile(src, f"<patch:{cls.__name__}>", "exec")
    exec(code, ns)
    for name, obj in ns.items():
        if callable(obj) and name not in namespace:
            setattr(cls, name, obj)


# ---- Lightweight domain stubs matching kvmd types ----


@dataclasses.dataclass(frozen=True)
class UsbKey:
    code: int
    is_modifier: bool = False


@dataclasses.dataclass(frozen=True)
class KeyEvent:
    key: UsbKey
    state: bool


@dataclasses.dataclass(frozen=True)
class ModifierEvent:
    modifier: UsbKey
    state: bool


@dataclasses.dataclass(frozen=True)
class MouseButtonEvent:
    button: int
    state: bool
    code: int = 0

    def __post_init__(self) -> None:
        object.__setattr__(
            self,
            "code",
            {1: 0x1, 2: 0x2, 3: 0x4, 4: 0x8, 5: 0x10}[self.button],
        )


@dataclasses.dataclass(frozen=True)
class MouseMoveEvent:
    to_x: int
    to_y: int


@dataclasses.dataclass(frozen=True)
class MouseRelativeEvent:
    delta_x: int
    delta_y: int

    def __post_init__(self) -> None:
        assert -127 <= self.delta_x <= 127
        assert -127 <= self.delta_y <= 127


class ClearEvent:
    pass


def make_keyboard_report(mods: set[UsbKey], keys: list[UsbKey | None]) -> bytes:
    m = 0
    for mod in mods:
        m |= mod.code
    return bytes([m, 0] + [0 if k is None else k.code for k in keys])


def make_mouse_report(buttons: int, x: int = 0, y: int = 0) -> bytes:
    return bytes([buttons, x & 0xFF, y & 0xFF])


class _FakeFlags:
    def __init__(self) -> None:
        self.updates: list[dict[str, Any]] = []

    def update(self, **kwargs: Any) -> None:
        self.updates.append(kwargs)


class _FakeLogger:
    def __init__(self) -> None:
        self.messages: list[str] = []

    def info(self, msg: str, *args: Any) -> None:
        self.messages.append(msg % args if args else msg)

    def debug(self, msg: str, *args: Any) -> None:
        self.messages.append(msg % args if args else msg)

    def error(self, msg: str, *args: Any) -> None:
        self.messages.append(msg % args if args else msg)

    def exception(self, msg: str, *args: Any) -> None:
        self.messages.append(msg % args if args else msg)


@dataclasses.dataclass(frozen=True)
class FakeWsSession:
    name: str
    kwargs: dict[str, Any] = dataclasses.field(default_factory=dict, hash=False)
    alive: bool = dataclasses.field(default=True, hash=False)
    sent_events: list[tuple[str, Any]] = dataclasses.field(default_factory=list, hash=False)

    def is_alive(self) -> bool:
        return self.alive

    async def send_event(self, event_type: str, event: Any) -> None:
        self.sent_events.append((event_type, event))


class _TestPatchHarness(unittest.TestCase):
    hunks: dict[str, list[list[str]]]

    @classmethod
    def setUpClass(cls) -> None:
        cls.patch_text = PATCH_PATH.read_text()
        cls.hunks = parse_patch_hunks(cls.patch_text)


class PatchStructureTests(_TestPatchHarness):
    def test_patch_targets_expected_files(self) -> None:
        self.assertEqual(set(self.hunks.keys()), EXPECTED_FILES)

    def test_patched_methods_compile_cleanly(self) -> None:
        kb_lines = self.hunks["kvmd/plugins/hid/otg/keyboard.py"][0]
        mouse_lines = self.hunks["kvmd/plugins/hid/otg/mouse.py"][0]
        dev_coalesce = self.hunks["kvmd/plugins/hid/otg/device.py"][2]
        srv_wrap = self.hunks["kvmd/apps/kvmd/server.py"][2]
        srv_hooks = self.hunks["kvmd/apps/kvmd/server.py"][5]

        sources = [
            extract_indented_def(kb_lines, "def __process_modifier_event"),
            extract_indented_def(kb_lines, "def __process_key_event"),
            extract_indented_def(mouse_lines, "def __process_button_event"),
            extract_indented_def(dev_coalesce, "def __coalesce_event"),
            extract_indented_def(srv_wrap, "def __wrap_hid_ws_handlers"),
            extract_indented_def(srv_hooks, "async def _broadcast_ws_event"),
            extract_indented_def(srv_hooks, "async def _on_ws_opened"),
            extract_indented_def(srv_hooks, "async def _on_ws_closed"),
        ]
        for src in sources:
            ast.parse(src)
            compile(src, "<patch>", "exec")

    def test_optional_glkvm_checkout_apply_and_py_compile(self) -> None:
        repo_dir = os.environ.get("GLKVM_REPO_DIR")
        if not repo_dir:
            self.skipTest("GLKVM_REPO_DIR not set")
        with tempfile.TemporaryDirectory() as tmp:
            dst = Path(tmp) / "glkvm"
            shutil.copytree(repo_dir, dst, symlinks=True)
            subprocess.run(
                ["git", "-C", str(dst), "apply", str(PATCH_PATH)],
                check=True,
                capture_output=True,
                text=True,
            )
            subprocess.run(
                [
                    "python3",
                    "-m",
                    "py_compile",
                    *[str(dst / rel) for rel in sorted(EXPECTED_FILES)],
                ],
                check=True,
            )


class KeyboardProcessIdempotencyTests(_TestPatchHarness):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()

        class _KeyboardHarness:
            def __init__(self) -> None:
                self._KeyboardProcess__pressed_modifiers: set[UsbKey] = set()
                self._KeyboardProcess__pressed_keys: list[UsbKey | None] = [None] * 6

            def _KeyboardProcess__clear_keys(self) -> None:
                self._KeyboardProcess__pressed_keys = [None] * 6

            def _KeyboardProcess__make_report(self) -> bytes:
                return make_keyboard_report(
                    self._KeyboardProcess__pressed_modifiers,
                    self._KeyboardProcess__pressed_keys,
                )

            def process_modifier(self, event: ModifierEvent) -> list[bytes]:
                return list(self._KeyboardHarness__process_modifier_event(event))

            def process_key(self, event: KeyEvent) -> list[bytes]:
                return list(self._KeyboardHarness__process_key_event(event))

        kb_lines = cls.hunks["kvmd/plugins/hid/otg/keyboard.py"][0]
        ns = {
            "Generator": Generator,
            "ModifierEvent": ModifierEvent,
            "KeyEvent": KeyEvent,
        }
        # Rename mangled private helper calls to match _KeyboardHarness.
        mod_src = extract_indented_def(kb_lines, "def __process_modifier_event").replace(
            "self.__", "self._KeyboardProcess__"
        )
        key_src = extract_indented_def(kb_lines, "def __process_key_event").replace(
            "self.__", "self._KeyboardProcess__"
        )
        mod_src = mod_src.replace("def __process_modifier_event", "def _KeyboardHarness__process_modifier_event")
        key_src = key_src.replace("def __process_key_event", "def _KeyboardHarness__process_key_event")
        bind_method(_KeyboardHarness, mod_src, ns)
        bind_method(_KeyboardHarness, key_src, ns)
        cls.KeyboardHarness = _KeyboardHarness

    def test_duplicate_modifier_press_and_release_are_idempotent(self) -> None:
        kb = self.KeyboardHarness()
        shift = UsbKey(0x02, is_modifier=True)

        self.assertEqual(kb.process_modifier(ModifierEvent(shift, True)), [b"\x02\x00\x00\x00\x00\x00\x00\x00"])
        # Duplicate state=True must emit 0 reports (no release-and-repress bounce).
        self.assertEqual(kb.process_modifier(ModifierEvent(shift, True)), [])
        self.assertEqual(kb.process_modifier(ModifierEvent(shift, False)), [b"\x00\x00\x00\x00\x00\x00\x00\x00"])
        # Duplicate state=False must emit 0 reports.
        self.assertEqual(kb.process_modifier(ModifierEvent(shift, False)), [])

    def test_duplicate_key_press_and_release_are_idempotent(self) -> None:
        kb = self.KeyboardHarness()
        key_a = UsbKey(0x04)

        self.assertEqual(kb.process_key(KeyEvent(key_a, True)), [b"\x00\x00\x04\x00\x00\x00\x00\x00"])
        self.assertEqual(kb.process_key(KeyEvent(key_a, True)), [])
        self.assertEqual(kb.process_key(KeyEvent(key_a, False)), [b"\x00\x00\x00\x00\x00\x00\x00\x00"])
        self.assertEqual(kb.process_key(KeyEvent(key_a, False)), [])

    def test_six_key_rollover_overflow_and_duplicate_when_full(self) -> None:
        kb = self.KeyboardHarness()
        keys = [UsbKey(0x04 + i) for i in range(7)]
        for k in keys[:6]:
            self.assertEqual(len(kb.process_key(KeyEvent(k, True))), 1)

        # Re-pressing an already-held key when all 6 slots are full must not clear slots.
        self.assertEqual(kb.process_key(KeyEvent(keys[0], True)), [])
        # Pressing a 7th distinct key clears the 6 slots then presses the 7th key.
        reports = kb.process_key(KeyEvent(keys[6], True))
        self.assertEqual(
            reports,
            [
                b"\x00\x00\x00\x00\x00\x00\x00\x00",
                bytes([0, 0, keys[6].code, 0, 0, 0, 0, 0]),
            ],
        )


class MouseProcessIdempotencyTests(_TestPatchHarness):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()

        class _MouseHarness:
            def __init__(self, absolute: bool) -> None:
                self.absolute = absolute
                self._MouseProcess__pressed_buttons = 0

            def _MouseProcess__make_report(self) -> bytes:
                return make_mouse_report(self._MouseProcess__pressed_buttons)

            def process_button(self, event: MouseButtonEvent) -> list[bytes]:
                return list(self._MouseHarness__process_button_event(event))

        mouse_lines = cls.hunks["kvmd/plugins/hid/otg/mouse.py"][0]
        btn_src = extract_indented_def(mouse_lines, "def __process_button_event").replace(
            "self.__", "self._MouseProcess__"
        )
        btn_src = btn_src.replace("def __process_button_event", "def _MouseHarness__process_button_event")
        bind_method(_MouseHarness, btn_src, {"Generator": Generator, "MouseButtonEvent": MouseButtonEvent})
        cls.MouseHarness = _MouseHarness

    def test_duplicate_button_press_and_release_are_idempotent_for_mouse_and_mouse_alt(self) -> None:
        for absolute in (True, False):
            mouse = self.MouseHarness(absolute=absolute)
            self.assertEqual(mouse.process_button(MouseButtonEvent(1, True)), [b"\x01\x00\x00"])
            # Duplicate down must emit 0 reports (no unintended double-click).
            self.assertEqual(mouse.process_button(MouseButtonEvent(1, True)), [])
            # Pressing right button keeps left held.
            self.assertEqual(mouse.process_button(MouseButtonEvent(2, True)), [b"\x03\x00\x00"])
            self.assertEqual(mouse.process_button(MouseButtonEvent(2, True)), [])
            # Releasing left keeps right held.
            self.assertEqual(mouse.process_button(MouseButtonEvent(1, False)), [b"\x02\x00\x00"])
            self.assertEqual(mouse.process_button(MouseButtonEvent(1, False)), [])
            self.assertEqual(mouse.process_button(MouseButtonEvent(2, False)), [b"\x00\x00\x00"])


class BaseDeviceProcessCoalescingTests(_TestPatchHarness):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        dev_hunks = cls.hunks["kvmd/plugins/hid/otg/device.py"]
        coalesce_src = extract_indented_def(dev_hunks[2], "def __coalesce_event").replace(
            "self.__", "self._BaseDeviceProcess__"
        )
        coalesce_src = coalesce_src.replace("def __coalesce_event", "def _BaseDeviceProcess__coalesce_event")

        # Extract the exact patched run-loop inner block from hunk 1.
        run_hunk_lines = dev_hunks[1]
        start = next(i for i, l in enumerate(run_hunk_lines) if "pending_event:" in l)
        end = next(i for i, l in enumerate(run_hunk_lines[start:], start) if l.strip() == "continue")
        block_lines = run_hunk_lines[start:end]
        dedented = textwrap.dedent("\n".join(block_lines)).replace("self.__", "self._BaseDeviceProcess__")
        drain_src = "def drain_from(self, event):\n    retries = 0\n" + textwrap.indent(dedented, "    ")

        # Reconstruct __ensure_device from hunk 4 with its 7-line unchanged header.
        ensure_body = "\n".join(dev_hunks[4]).replace("self.__", "self._BaseDeviceProcess__")
        ensure_src = (
            "def ensure_device(self) -> bool:\n"
            "    if self._BaseDeviceProcess__noop:\n"
            "        return True\n"
            "    logger = self._BaseDeviceProcess__get_logger()\n"
            "    if self._BaseDeviceProcess__is_hid_suspended():\n"
            "        self._BaseDeviceProcess__close_device()\n"
            "        self._BaseDeviceProcess__state_flags.update(online=False)\n"
            "        return False\n"
            + textwrap.indent(textwrap.dedent(ensure_body), "    ")
        )

        class _DeviceHarness:
            def __init__(self, *, noop: bool = True) -> None:
                self._BaseDeviceProcess__events_queue: queue.Queue[Any] = queue.Queue()
                self._BaseDeviceProcess__stop_event = types.SimpleNamespace(is_set=lambda: False)
                self._BaseDeviceProcess__write_retries = 3
                self._BaseDeviceProcess__name = "mouse"
                self._BaseDeviceProcess__noop = noop
                self._BaseDeviceProcess__device_path = "/dev/hidg1"
                self._BaseDeviceProcess__read_size = 0
                self._BaseDeviceProcess__select_timeout = 0.1
                self._BaseDeviceProcess__fd = -1
                self._BaseDeviceProcess__no_device_reported = False
                self._BaseDeviceProcess__write_select_fail_count = 0
                self._BaseDeviceProcess__state_flags = _FakeFlags()
                self._logger = _FakeLogger()
                self.processed_events: list[Any] = []
                self.written_reports: list[Any] = []
                self.closed_count = 0
                self.suspended = False

            def _BaseDeviceProcess__get_logger(self) -> _FakeLogger:
                return self._logger

            def _BaseDeviceProcess__is_hid_suspended(self) -> bool:
                return self.suspended

            def _BaseDeviceProcess__is_power_of_two(self, n: int) -> bool:
                return n > 0 and (n & (n - 1)) == 0

            def _BaseDeviceProcess__close_device(self) -> None:
                if self._BaseDeviceProcess__fd >= 0:
                    self._BaseDeviceProcess__fd = -1
                    self.closed_count += 1

            def _BaseDeviceProcess__ensure_device(self) -> bool:
                return self.ensure_device()

            def _BaseDeviceProcess__write_report(self, report: Any) -> bool:
                self.written_reports.append(report)
                return True

            def _process_event(self, event: Any) -> list[Any]:
                self.processed_events.append(event)
                return [event]

        cls.coalesce_src = coalesce_src
        cls.drain_src = drain_src
        cls.ensure_src = ensure_src
        cls.DeviceHarness = _DeviceHarness

    def _make_device(self, *, noop: bool = True, os_mod: Any = os, select_mod: Any = None) -> Any:
        dev = self.DeviceHarness(noop=noop)
        ns: dict[str, Any] = {
            "BaseEvent": object,
            "MouseMoveEvent": MouseMoveEvent,
            "MouseRelativeEvent": MouseRelativeEvent,
            "queue": queue,
            "os": os_mod,
            "select": select_mod,
            "tools": types.SimpleNamespace(efmt=str),
        }
        bind_method(type(dev), self.coalesce_src, ns)
        bind_method(type(dev), self.drain_src, ns)
        bind_method(type(dev), self.ensure_src, ns)
        return dev

    def test_coalesces_50_mouse_moves_before_button_and_processes_button_in_loop(self) -> None:
        dev = self._make_device()
        q = dev._BaseDeviceProcess__events_queue
        first = MouseMoveEvent(1, 1)
        for i in range(2, 51):
            q.put_nowait(MouseMoveEvent(i, i * 2))
        click = MouseButtonEvent(1, True)
        q.put_nowait(click)

        dev.drain_from(first)

        # 50 moves coalesced to 1 write (the 50th move), followed immediately in-loop by the click.
        self.assertEqual(dev.written_reports, [MouseMoveEvent(50, 100), click])
        # Stopping button event was processed in-loop without re-queueing.
        self.assertTrue(q.empty())

    def test_coalesces_moves_around_clear_event_preserving_fifo_order(self) -> None:
        dev = self._make_device()
        q = dev._BaseDeviceProcess__events_queue
        first = MouseMoveEvent(10, 10)
        q.put_nowait(MouseMoveEvent(20, 20))
        clear = ClearEvent()
        q.put_nowait(clear)
        q.put_nowait(MouseMoveEvent(30, 30))

        dev.drain_from(first)
        self.assertEqual(dev.written_reports, [MouseMoveEvent(20, 20), clear])
        dev.drain_from(q.get_nowait())
        self.assertEqual(dev.written_reports, [MouseMoveEvent(20, 20), clear, MouseMoveEvent(30, 30)])
        self.assertTrue(q.empty())

    def test_coalesces_relative_moves_without_clamping_overflow_and_preserves_order(self) -> None:
        dev = self._make_device()
        q = dev._BaseDeviceProcess__events_queue
        first = MouseRelativeEvent(60, 60)
        q.put_nowait(MouseRelativeEvent(60, 60))
        q.put_nowait(MouseRelativeEvent(30, 30))
        click = MouseButtonEvent(1, True)
        q.put_nowait(click)
        q.put_nowait(MouseRelativeEvent(-80, -80))
        q.put_nowait(MouseRelativeEvent(-80, -80))

        dev.drain_from(first)
        # Positive batch stops at (120, 120) so 30 overflow is NOT clamped/discarded;
        # next is (30, 30), then click, all drained in-loop ahead of remaining items.
        self.assertEqual(
            dev.written_reports[:3],
            [MouseRelativeEvent(120, 120), MouseRelativeEvent(30, 30), click],
        )
        # Remaining negative pair drains without clamping (-160 splits into -80 and -80).
        dev.drain_from(q.get_nowait())
        self.assertEqual(
            dev.written_reports[3:],
            [MouseRelativeEvent(-80, -80), MouseRelativeEvent(-80, -80)],
        )
        self.assertTrue(q.empty())

    def test_skips_os_path_exists_when_fd_is_open_and_closes_when_missing(self) -> None:
        exists_calls: list[str] = []

        def fake_exists(path: str) -> bool:
            exists_calls.append(path)
            return path == "/dev/hidg1"

        fake_os = types.SimpleNamespace(
            O_NONBLOCK=1,
            O_RDWR=2,
            O_WRONLY=4,
            path=types.SimpleNamespace(exists=fake_exists),
            open=mock.Mock(return_value=42),
        )
        fake_select = types.SimpleNamespace(select=mock.Mock(return_value=([], [42], [])))
        dev = self._make_device(noop=False, os_mod=fake_os, select_mod=fake_select)

        # First call with fd < 0 checks existence once and opens fd=42.
        self.assertTrue(dev.ensure_device())
        self.assertEqual(exists_calls, ["/dev/hidg1"])
        self.assertEqual(dev._BaseDeviceProcess__fd, 42)

        # Subsequent calls with fd >= 0 must skip os.path.exists completely.
        exists_calls.clear()
        for _ in range(10):
            self.assertTrue(dev.ensure_device())
        self.assertEqual(exists_calls, [])

        # If select reports not writable and device node vanished, close fd.
        fake_select.select.return_value = ([], [], [])
        fake_os.path.exists = lambda path: False
        self.assertFalse(dev.ensure_device())
        self.assertEqual(dev._BaseDeviceProcess__fd, -1)
        self.assertEqual(dev.closed_count, 1)


class KvmdServerSessionAndEventsTests(_TestPatchHarness):
    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        srv_hunks = cls.hunks["kvmd/apps/kvmd/server.py"]
        wrap_src = extract_indented_def(srv_hunks[2], "def __wrap_hid_ws_handlers").replace(
            "self.__", "self._KvmdServer__"
        )
        wrap_src = wrap_src.replace("def __wrap_hid_ws_handlers", "def _ServerHarness__wrap_hid_ws_handlers")

        hooks_lines = srv_hunks[5]
        bcast_src = extract_indented_def(hooks_lines, "async def _broadcast_ws_event").replace(
            "self.__", "self._KvmdServer__"
        )
        opened_src = extract_indented_def(hooks_lines, "async def _on_ws_opened").replace(
            "self.__", "self._KvmdServer__"
        )
        closed_src = extract_indented_def(hooks_lines, "async def _on_ws_closed").replace(
            "self.__", "self._KvmdServer__"
        )

        # Reconstruct __ws_handler by combining Hunk 2's top and Hunk 3's bottom with the
        # unchanged client_ip/user_agent/parse_user_agent lines between them.
        ws_top = extract_indented_def(srv_hunks[2], "async def __ws_handler", dedent=False)
        ws_combined = textwrap.dedent(
            ws_top
            + '\n                    "unknown"\n'
            + '        user_agent = req.headers.get("User-Agent", "unknown")\n'
            + "        device_type, browser = parse_user_agent(user_agent)\n"
            + "\n".join(srv_hunks[3])
        ).replace("self.__", "self._KvmdServer__").replace("async def __ws_handler", "async def ws_handler")

        hid_ws_src = (
            "async def hid_ws_handler(self, req: Request) -> WebSocketResponse:\n"
            + "\n".join(srv_hunks[4])
            + '\n            browser="gl-pion",\n'
            + '            auth_token="",\n'
            + "        ) as ws:\n"
            + "            return (await self._ws_loop(ws))"
        ).replace("self.__", "self._KvmdServer__")

        class _FakeHid:
            def __init__(self) -> None:
                self.clear_calls = 0

            def clear_events(self) -> None:
                self.clear_calls += 1

        class _FakeHidApi:
            def __init__(self) -> None:
                self.keymaps_calls = 0
                self.received_hid: list[tuple[FakeWsSession, Any]] = []

            async def get_keymaps(self) -> dict[str, Any]:
                self.keymaps_calls += 1
                return {"keymaps": {"default": "en-us", "available": ["en-us"]}}

            async def __ws_bin_key_handler(self, ws: FakeWsSession, data: bytes) -> None:
                self.received_hid.append((ws, data))

            __ws_bin_key_handler._ws_exposed = True
            __ws_bin_key_handler._ws_binary = True
            __ws_bin_key_handler._ws_event_type = "1"

            async def __ws_key_handler(self, ws: FakeWsSession, event: dict[str, Any]) -> None:
                self.received_hid.append((ws, event))

            __ws_key_handler._ws_exposed = True
            __ws_key_handler._ws_binary = False
            __ws_key_handler._ws_event_type = "key"

        class _SessionCtx:
            def __init__(self, server: Any, ws: FakeWsSession) -> None:
                self.server = server
                self.ws = ws

            async def __aenter__(self) -> FakeWsSession:
                self.server.sessions.append(self.ws)
                await self.server._on_ws_opened(self.ws)
                return self.ws

            async def __aexit__(self, *args: Any) -> None:
                self.server.sessions.remove(self.ws)
                await self.server._on_ws_closed(self.ws)

        class _ServerHarness:
            _KvmdServer__EV_HID_KEYMAPS_STATE = "hid_keymaps"

            def __init__(self) -> None:
                self._KvmdServer__hid = _FakeHid()
                self._KvmdServer__hid_wss: set[FakeWsSession] = set()
                self._KvmdServer__hid_api = _FakeHidApi()
                self._KvmdServer__streamer_notifier = types.SimpleNamespace(notify=lambda: None)
                self.sub_triggers = 0

                async def _trigger() -> None:
                    self.sub_triggers += 1

                self._KvmdServer__subsystems = [
                    types.SimpleNamespace(event_type="hid", trigger_state=_trigger),
                    types.SimpleNamespace(event_type="streamer", trigger_state=_trigger),
                ]
                self.sessions: list[FakeWsSession] = []
                self.loop_sessions: list[FakeWsSession] = []
                self._ServerHarness__wrap_hid_ws_handlers()

            def _get_wss(self) -> list[FakeWsSession]:
                return list(self.sessions)

            def _ws_session(self, req: Any, **kwargs: Any) -> _SessionCtx:
                ws = FakeWsSession(name=req.name, kwargs=dict(kwargs))
                return _SessionCtx(self, ws)

            async def _ws_loop(self, ws: FakeWsSession) -> FakeWsSession:
                self.loop_sessions.append(ws)
                return ws

        def valid_bool(val: Any) -> bool:
            if isinstance(val, bool):
                return val
            s = str(val).strip().lower()
            if s in ("1", "true", "yes"):
                return True
            if s in ("0", "false", "no"):
                return False
            raise ValueError(val)

        ns: dict[str, Any] = {
            "Any": Any,
            "Callable": Callable,
            "Request": Any,
            "Response": Any,
            "WebSocketResponse": Any,
            "WsSession": FakeWsSession,
            "__version__": "4.82",
            "asyncio": asyncio,
            "inspect": inspect,
            "types": types,
            "valid_bool": valid_bool,
            "exposed_http": lambda *a, **kw: (lambda fn: fn),
            "parse_user_agent": lambda ua: ("desktop", "overlook"),
            "aiotools": types.SimpleNamespace(create_short_task=lambda coro: coro.close() if inspect.iscoroutine(coro) else None),
            "tools": types.SimpleNamespace(run_command=lambda *a, **kw: None),
        }
        for src in (wrap_src, bcast_src, opened_src, closed_src, ws_combined, hid_ws_src):
            bind_method(_ServerHarness, src, ns)

        cls.ServerHarness = _ServerHarness

    def test_passive_observer_and_stale_hid_close_do_not_clear_active_hid_session(self) -> None:
        async def run_test() -> None:
            srv = self.ServerHarness()
            hid = srv._KvmdServer__hid
            hid_api = srv._KvmdServer__hid_api

            obs1 = FakeWsSession("observer-1", {"events": True})
            obs2 = FakeWsSession("observer-2", {"events": True})
            hid1 = FakeWsSession("hid-1", {"events": False})
            hid2 = FakeWsSession("hid-2", {"events": False})

            # Passive observer opens and closes when no HID session is active:
            # _on_ws_opened clears once on cold start; _on_ws_closed ignores non-HID observer.
            await srv._on_ws_opened(obs1)
            self.assertEqual(hid.clear_calls, 1)
            await srv._on_ws_closed(obs1)
            self.assertEqual(hid.clear_calls, 1)

            # Active HID session connects and sends binary key frame -> enters __hid_wss.
            await srv._on_ws_opened(hid1)
            self.assertEqual(hid.clear_calls, 2)
            await getattr(hid_api, "_FakeHidApi__ws_bin_key_handler")(hid1, b"\x01KeyA")
            self.assertIn(hid1, srv._KvmdServer__hid_wss)

            # While hid1 is active, opening & closing a passive observer must NOT clear HID state.
            await srv._on_ws_opened(obs2)
            await srv._on_ws_closed(obs2)
            self.assertEqual(hid.clear_calls, 2)

            # New HID session hid2 connects and sends text HID event -> __hid_wss = {hid1, hid2}.
            await srv._on_ws_opened(hid2)
            await getattr(hid_api, "_FakeHidApi__ws_key_handler")(hid2, {"key": "KeyB", "state": True})
            self.assertEqual(srv._KvmdServer__hid_wss, {hid1, hid2})

            # Stale hid1 finally closes (e.g., delayed rtty teardown) -> must NOT clear hid2's keys.
            await srv._on_ws_closed(hid1)
            self.assertEqual(hid.clear_calls, 2)
            self.assertEqual(srv._KvmdServer__hid_wss, {hid2})

            # Last HID session hid2 closes -> must clear HID events.
            await srv._on_ws_closed(hid2)
            self.assertEqual(hid.clear_calls, 3)
            self.assertEqual(srv._KvmdServer__hid_wss, set())

        asyncio.run(run_test())

    def test_events_zero_skips_trigger_state_and_broadcast_polling(self) -> None:
        async def run_test() -> None:
            srv = self.ServerHarness()
            quiet_ws = FakeWsSession("quiet", {"events": False}, alive=True)
            ui_ws = FakeWsSession("ui", {"events": True}, alive=True)
            pion_ws = FakeWsSession("pion", {"events": False}, alive=True)
            srv.sessions.extend([quiet_ws, ui_ws, pion_ws])

            await srv._broadcast_ws_event("hid", {"online": True})
            self.assertEqual(quiet_ws.sent_events, [])
            self.assertEqual(pion_ws.sent_events, [])
            self.assertEqual(ui_ws.sent_events, [("hid", {"online": True})])

            # Test __ws_handler with ?events=0 vs default ?events=1
            srv.sessions.clear()
            req_quiet = types.SimpleNamespace(name="quiet-req", query={"stream": "1", "events": "0"}, headers={}, cookies={})
            ws_quiet = await srv.ws_handler(req_quiet)
            self.assertFalse(ws_quiet.kwargs["events"])
            self.assertEqual(ws_quiet.sent_events, [])
            self.assertEqual(srv.sub_triggers, 0)
            self.assertEqual(srv._KvmdServer__hid_api.keymaps_calls, 0)

            req_ui = types.SimpleNamespace(name="ui-req", query={"stream": "1"}, headers={}, cookies={})
            ws_ui = await srv.ws_handler(req_ui)
            self.assertTrue(ws_ui.kwargs["events"])
            self.assertEqual(ws_ui.sent_events[0][0], "loop")
            self.assertEqual(srv.sub_triggers, 2)
            self.assertEqual(srv._KvmdServer__hid_api.keymaps_calls, 1)

            # /hid/ws also disables events broadcasts.
            req_pion = types.SimpleNamespace(name="pion-req", query={}, headers={}, cookies={})
            ws_pion = await srv.hid_ws_handler(req_pion)
            self.assertFalse(ws_pion.kwargs["events"])

        asyncio.run(run_test())


if __name__ == "__main__":
    unittest.main()
