#!/usr/bin/python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Host-requested desktop clipboard and serial TTY geometry over virtio-vsock."""

import fcntl
import json
import os
import select
from pathlib import Path
import socket
import socketserver
import stat
import struct
import subprocess
import tempfile
import threading
import time
import sys
import uuid
import termios

PORT = 31337
LIMIT = 2 * 1024 * 1024


def desktop_environment():
    directory = Path('/run/user/1000')
    displays = sorted(p.name for p in directory.glob('wayland-*')
                      if stat.S_ISSOCK(p.stat().st_mode))
    if not displays:
        raise RuntimeError('The Wayland desktop is not ready')
    return ['runuser', '-u', 'debian', '--', 'env',
            f'XDG_RUNTIME_DIR={directory}',
            f'DBUS_SESSION_BUS_ADDRESS=unix:path={directory}/bus',
            f'WAYLAND_DISPLAY={displays[0]}', 'LC_ALL=C']


def clipboard(arguments, contents=None):
    # wl-copy forks a clipboard owner that outlives the request. Pipes make
    # communicate() wait for that owner's inherited stderr to close.
    with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
        result = subprocess.run(desktop_environment() + arguments, input=contents,
                                stdout=output, stderr=errors, timeout=5)
        if result.returncode:
            errors.seek(0)
            detail = errors.read(8192).decode('utf-8', errors='replace').strip()
            if arguments == ['wl-paste', '--list-types'] and detail.startswith('Nothing is copied'):
                return ''
            raise RuntimeError(detail or 'The desktop clipboard is unavailable')
        output.seek(0)
        text = output.read(LIMIT + 1)
        if len(text) > LIMIT:
            raise ValueError('Clipboard text exceeds 2 MiB')
        return text.decode('utf-8', errors='strict')


class Clipboard:
    """One desktop selection, with conditional writes and event-driven refresh."""

    def __init__(self, read=None, write=None):
        self.read = read or self.read_text
        self.write = write or (lambda text: clipboard(
            ['wl-copy', '--type', 'text/plain;charset=utf-8'], text.encode('utf-8')))
        self.lock = threading.RLock()
        self.changed = threading.Condition(self.lock)
        self.text = None
        self.revision = None
        self.observer = None
        self.available = False

    @staticmethod
    def read_text():
        types = clipboard(['wl-paste', '--list-types']).splitlines()
        if not any(t == 'UTF8_STRING' or t == 'TEXT' or t == 'STRING' or
                   t.startswith('text/plain') for t in types):
            return None
        return clipboard(['wl-paste', '--no-newline', '--type', 'text'])

    def refresh(self):
        text = self.read()
        if self.revision is None or text != self.text:
            self.text = text
            self.revision = uuid.uuid4().hex
            self.changed.notify_all()
        self.available = True

    def snapshot(self):
        return {'text': self.text, 'revision': self.revision}

    def state(self, text=None, expected=None, writing=False, wait=0):
        with self.lock:
            if not self.available:
                self.refresh()
            if self.observer is None:
                self.observer = threading.Thread(target=self.watch, daemon=True)
                self.observer.start()
            if not writing:
                if expected == self.revision and wait:
                    self.changed.wait_for(lambda: expected != self.revision, timeout=wait / 1000)
                return self.snapshot()
            # Refresh under the same lock as the write: a queued watch event
            # must never let a stale host overwrite a newer desktop selection.
            self.refresh()
            if expected is not None and expected != self.revision:
                return dict(self.snapshot(), applied=False)
            if text != self.text:
                self.write(text)
                self.text = text
                self.revision = uuid.uuid4().hex
                self.changed.notify_all()
            return dict(self.snapshot(), applied=True)

    def watch(self):
        while True:
            process = None
            try:
                command = desktop_environment() + [
                    'wl-paste', '--watch', sys.executable,
                    str(Path(__file__).resolve()), '--clipboard-notify']
                process = subprocess.Popen(command, stdout=subprocess.PIPE,
                                           stderr=subprocess.DEVNULL, start_new_session=True)
                while process.poll() is None:
                    if not select.select([process.stdout], [], [], 1)[0]:
                        continue
                    if not os.read(process.stdout.fileno(), 4096):
                        break
                    with self.lock:
                        # Re-read the current selection rather than publishing
                        # the contents of an older queued notification.
                        self.refresh()
                raise RuntimeError('The desktop clipboard observer disconnected')
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
                with self.lock:
                    self.available = False
            finally:
                if process is not None:
                    if process.poll() is None:
                        try:
                            os.killpg(process.pid, 15)
                        except ProcessLookupError:
                            pass
                    try:
                        process.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(process.pid, 9)
                        except ProcessLookupError:
                            pass
                        process.wait(timeout=2)
                    process.stdout.close()
            threading.Event().wait(1)


selection = Clipboard()


def dispatch(request):
    if request.get('version') != 1:
        raise ValueError('Unsupported session protocol')
    operation = request.get('operation')
    if operation == 'clipboard-write':
        text = request['text']
        if not isinstance(text, str) or '\0' in text:
            raise ValueError('Clipboard data must be text without NUL characters')
        return selection.state(text=text, expected=request.get('revision'), writing=True)
    if operation == 'clipboard-state':
        wait = request.get('waitMilliseconds', 0)
        if type(wait) is not int or not 0 <= wait <= 1000:
            raise ValueError('Invalid clipboard observation deadline')
        return selection.state(expected=request.get('revision'), wait=wait)
    if operation == 'clipboard-read':
        return {'text': clipboard(['wl-paste', '--no-newline', '--type', 'text'])}
    if operation == 'terminal-size':
        rows, columns = request['rows'], request['columns']
        if (type(rows) is not int or type(columns) is not int or
                not 1 <= rows <= 65535 or not 1 <= columns <= 65535):
            raise ValueError('Invalid terminal geometry')
        descriptor = os.open('/dev/ttyS0', os.O_RDWR | os.O_NOCTTY | os.O_CLOEXEC)
        try:
            fcntl.ioctl(descriptor, termios.TIOCSWINSZ, struct.pack('HHHH', rows, columns, 0, 0))
            actual = fcntl.ioctl(descriptor, termios.TIOCGWINSZ, bytes(8))
            actual_rows, actual_columns, _, _ = struct.unpack('HHHH', actual)
            return {'rows': actual_rows, 'columns': actual_columns}
        finally:
            os.close(descriptor)
    raise ValueError('Unknown session operation')


def receive(connection, length):
    result = bytearray()
    while len(result) < length:
        block = connection.recv(length - len(result))
        if not block:
            raise EOFError('Session request ended early')
        result.extend(block)
    return result


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        if self.client_address[0] != socket.VMADDR_CID_HOST:
            return
        self.request.settimeout(10)
        try:
            length, = struct.unpack('!I', receive(self.request, 4))
            if not 0 < length <= LIMIT:
                raise ValueError('Invalid session request length')
            request = json.loads(receive(self.request, length))
            response = dict(version=1, ok=True, **dispatch(request))
        except (OSError, EOFError, ValueError, KeyError, RuntimeError,
                subprocess.SubprocessError) as error:
            response = dict(version=1, ok=False, error=str(error))
        encoded = json.dumps(response, ensure_ascii=False).encode('utf-8')
        if len(encoded) > LIMIT:
            encoded = b'{"version":1,"ok":false,"error":"Clipboard text exceeds 2 MiB"}'
        try:
            self.request.sendall(struct.pack('!I', len(encoded)) + encoded)
        except OSError:
            pass


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    address_family = socket.AF_VSOCK
    daemon_threads = True
    block_on_close = False

    def server_bind(self):
        # TCPServer's implementation resolves the first address element as
        # an IP hostname; a vsock address contains a numeric context ID.
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()


if __name__ == '__main__' and sys.argv[1:] == ['--clipboard-notify']:
    # wl-paste supplies the selection on stdin, including empty/non-text
    # changes. Drain it without retaining data; the service reads the latest.
    deadline = time.monotonic() + 5
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([sys.stdin], [], [], remaining)[0]:
            break
        if not os.read(sys.stdin.fileno(), 65536):
            break
    sys.stdout.buffer.write(b'x')
    sys.stdout.buffer.flush()
elif __name__ == '__main__':
    with Server((socket.VMADDR_CID_ANY, PORT), Handler) as server:
        server.serve_forever()
