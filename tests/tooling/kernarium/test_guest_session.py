#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Clipboard revisions protect real selection ownership and preserve text."""
import importlib.util
from pathlib import Path
import socket
import select
import subprocess
import sys
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
SOURCE = ROOT / 'tools/rootfs/starter/guest/kernarium-session.py'
spec = importlib.util.spec_from_file_location('guest_session', SOURCE)
session = importlib.util.module_from_spec(spec)
with mock.patch.object(socket, 'AF_VSOCK', 40, create=True):
    spec.loader.exec_module(session)


def helper_command():
    # The notification helper uses no socket on the non-Linux test host.
    code = ("import runpy,socket,sys; socket.AF_VSOCK=40; "
            "sys.argv=[sys.argv[1],'--clipboard-notify']; "
            "runpy.run_path(sys.argv[0],run_name='__main__')")
    return [sys.executable, '-B', '-c', code, str(SOURCE)]


class Desktop:
    def __init__(self):
        self.text = None
        self.writes = []
        self.reads = 0

    def read(self):
        self.reads += 1
        return self.text

    def write(self, text):
        self.text = text
        self.writes.append(text)


class ClipboardTests(unittest.TestCase):
    def setUp(self):
        self.desktop = Desktop()
        self.selection = session.Clipboard(self.desktop.read, self.desktop.write)
        # The fixture publishes desktop changes itself instead of starting a
        # Wayland process. Production snapshots use the same event cache.
        self.selection.observer = object()
        self.patch = mock.patch.object(session, 'selection', self.selection)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def request(self, operation, **arguments):
        if operation == 'clipboard-state':
            with self.selection.lock:
                self.selection.refresh()
        return session.dispatch(dict(version=1, operation=operation, **arguments))

    def test_empty_selection_accepts_first_copy_and_preserves_exact_utf8(self):
        before = self.request('clipboard-state')
        text = "Кириллица 📋\r\n'quotes'\n\n"
        reply = self.request('clipboard-write', text=text, revision=before['revision'])
        self.assertTrue(reply['applied'])
        self.assertNotEqual(reply['revision'], before['revision'])
        self.assertEqual(self.desktop.text.encode(), text.encode())
        self.assertEqual(self.request('clipboard-state'), {k: reply[k] for k in ('text', 'revision')})

    def test_idle_observation_uses_the_cache_until_a_desktop_event(self):
        first = self.selection.state()
        reads = self.desktop.reads
        for _ in range(3):
            self.assertEqual(self.selection.state(), first)
        self.assertEqual(self.desktop.reads, reads)
        self.desktop.text = 'desktop event'
        with self.selection.lock:
            self.selection.refresh()
        self.assertEqual(self.selection.state()['text'], 'desktop event')
        self.assertEqual(self.desktop.reads, reads + 1)

    def test_guest_copy_wins_over_write_based_on_older_snapshot(self):
        before = self.request('clipboard-state')
        self.desktop.text = 'new guest copy'
        reply = self.request('clipboard-write', text='old host copy', revision=before['revision'])
        self.assertFalse(reply['applied'])
        self.assertEqual(reply['text'], 'new guest copy')
        self.assertEqual(self.desktop.writes, [])

    def test_echoes_do_not_create_revisions_or_reset_clipboard_ownership(self):
        first = self.request('clipboard-write', text='same')
        for _ in range(3):
            same = self.request('clipboard-write', text='same', revision=first['revision'])
            self.assertEqual(same['revision'], first['revision'])
        self.assertEqual(self.desktop.writes, ['same'])

    def test_selection_changes_and_restart_invalidate_old_revision(self):
        self.desktop.text = 'first'
        first = self.request('clipboard-state')
        self.desktop.text = None
        empty = self.request('clipboard-state')
        self.assertIsNone(empty['text'])
        self.assertNotEqual(first['revision'], empty['revision'])
        restarted = session.Clipboard(self.desktop.read, self.desktop.write)
        restarted.observer = object()
        self.assertNotEqual(restarted.state()['revision'], empty['revision'])

    def test_failed_write_does_not_publish_success_or_change_revision(self):
        before = self.selection.state()
        with mock.patch.object(self.selection, 'write', side_effect=RuntimeError('disconnected')):
            with self.assertRaisesRegex(RuntimeError, 'disconnected'):
                self.selection.state('new', before['revision'], writing=True)
        self.assertEqual(self.selection.state(), before)

    def test_invalid_text_is_rejected_without_writing(self):
        for text in (None, 42, 'a\0b'):
            with self.assertRaises(ValueError):
                self.request('clipboard-write', text=text)
        self.assertEqual(self.desktop.writes, [])

    def test_observation_wakes_for_guest_copy_and_has_a_deadline(self):
        first = self.selection.state()
        replies = []
        started = threading.Event()
        def observe():
            started.set()
            replies.append(self.selection.state(expected=first['revision'], wait=1000))
        thread = threading.Thread(target=observe)
        thread.start()
        self.assertTrue(started.wait(1))
        with self.selection.lock:
            self.desktop.text = 'event-driven copy'
            self.selection.refresh()
        thread.join(timeout=2)
        self.assertFalse(thread.is_alive())
        self.assertEqual(replies[0]['text'], 'event-driven copy')
        now = self.selection.state()
        before = time.monotonic()
        self.assertEqual(self.selection.state(expected=now['revision'], wait=30), now)
        self.assertLess(time.monotonic() - before, 1)

    def test_observation_rejects_unbounded_or_invalid_deadlines(self):
        for wait in (-1, 1001, True, '300'):
            with self.assertRaises(ValueError):
                self.request('clipboard-state', waitMilliseconds=wait)

    def test_watch_helper_drains_binary_selection_and_notifies_once(self):
        result = subprocess.run(helper_command(),
                                input=b'\xff\0' * 100000, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b'x')

    def test_watch_helper_bounds_a_selection_owner_that_never_closes(self):
        process = subprocess.Popen(helper_command(), stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            self.assertTrue(select.select([process.stdout], [], [], 8)[0])
            self.assertEqual(process.stdout.read(1), b'x')
            self.assertEqual(process.wait(timeout=2), 0)
        finally:
            process.stdin.close()
            if process.poll() is None:
                process.kill()
                process.wait(timeout=2)
            process.stdout.close()
            process.stderr.close()


if __name__ == '__main__':
    unittest.main()
