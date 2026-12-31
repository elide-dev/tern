"""Real iOS simulator lifecycle regression; only a uniquely named, temporary simulator is changed."""
import base64
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import termios
import threading
import time
import uuid

root = Path(__file__).resolve().parents[1]
helper = root / 'dist/elide-tern-ios'
screen = root / 'dist/elide-tern-ios-screen'
name = 'tern-regression-' + uuid.uuid4().hex


def call(command, *options, succeeds=True, timeout=360):
    result = subprocess.run([str(helper), command, '--json', *options], capture_output=True, text=True, timeout=timeout)
    value = json.loads(result.stdout)
    assert (result.returncode == 0) == succeeds, (command, value, result.stderr)
    return value


def display_check(udid):
    """Plays a kitty-graphics terminal over a pty: one frame must arrive and the exit must restore the screen."""
    environment = {key: value for key, value in os.environ.items() if key != 'TERM_PROGRAM'}
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 60, 0, 0))
    process = subprocess.Popen([str(helper), 'display', '--udid', udid, '--name', name], stdin=slave,
                               stdout=slave, stderr=slave, env=environment, start_new_session=True)
    os.close(slave)
    buffer = b''
    deadline = time.monotonic() + 90

    def read_until(found):
        nonlocal buffer
        while not found():
            assert time.monotonic() < deadline, buffer[-2000:]
            if select.select([master], [], [], 0.2)[0]:
                try:
                    buffer += os.read(master, 1 << 20)
                except OSError:
                    return
    try:
        read_until(lambda: b'\x1b[c' in buffer)
        # Graphics, pixel mouse, kitty keyboard, 10x20 px cells, 600x800 px window, DA1.
        os.write(master, b'\x1b_Gi=31;OK\x1b\\' + b'\x1b[?1016;2$y' + b'\x1b[?0u' + b'\x1b[6;20;10t'
                 + b'\x1b[4;800;600t' + b'\x1b[?62;c')
        frame = rb'\x1b_Ga=T,f=(24|32),s=(\d+),v=(\d+),i=1,[^;]*t=f;([A-Za-z0-9+/=]+)\x1b\\'
        read_until(lambda: re.search(frame, buffer))
        depth, width, height, encoded = re.search(frame, buffer).groups()
        width, height = int(width), int(height)
        # The frame fills at most the 60x37-cell area above the toolbar's three rows.
        assert 0 < width <= 600 and 0 < height <= 740, (width, height)
        assert os.path.getsize(base64.b64decode(encoded)) == width * height * (4 if depth == b'32' else 3)
        os.write(master, b'\x1b_Gi=1;OK\x1b\\')
        # The generic device frame follows, drawn over the screen's edges.
        read_until(lambda: re.search(rb'\x1b_Ga=T,f=32,s=\d+,v=\d+,i=2,', buffer))
        process.send_signal(signal.SIGHUP)
        # Keep reading: the exit restores the terminal, and an unread pty would stall that output.
        read_until(lambda: process.poll() is not None)
        assert process.wait(10) == 0
        assert b'\x1b[?1049l' in buffer, buffer[-2000:]
    finally:
        if process.poll() is None:
            process.kill()
        os.close(master)
    result = subprocess.run([str(helper), 'display', '--udid', udid], stdin=subprocess.DEVNULL,
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 1 and 'interactive terminal' in result.stderr, result


def chrome_check(type_identifier):
    """The screen helper's --chrome mode: the device type's frame, its screen cut out to the simulator's size."""
    types = json.loads(subprocess.run(['xcrun', 'simctl', 'list', '--json', 'devicetypes'], capture_output=True,
                                      text=True, timeout=60, check=True).stdout)['devicetypes']
    resources = Path(next(item['bundlePath'] for item in types if item['identifier'] == type_identifier)) / 'Contents/Resources'
    profile = json.loads(subprocess.run(['plutil', '-convert', 'json', '-o', '-', str(resources / 'profile.plist')],
                                        capture_output=True, text=True, timeout=30, check=True).stdout)
    chrome = next(bundle / 'Contents/Resources' for bundle in Path('/Library/Developer/DeviceKit/Chrome').glob('*.devicechrome')
                  if json.loads((bundle / 'Contents/Resources/chrome.json').read_text()).get('identifier') == profile['chromeIdentifier'])
    if 'mainScreenWidth' in profile:
        width, height, scale = (int(profile['mainScreen' + key]) for key in ['Width', 'Height', 'Scale'])
    else:  # Xcode 27.2
        capabilities = json.loads(subprocess.run(['plutil', '-convert', 'json', '-o', '-', str(resources / 'capabilities.plist')],
                                                 capture_output=True, text=True, timeout=30, check=True).stdout)['capabilities']
        width, height, scale = (int(capabilities['ScreenDimensionsCapability']['main-screen-' + key])
                                for key in ['width', 'height', 'scale'])
    mask = ['--mask', str(resources / (profile['framebufferMask'] + '.pdf'))] if profile.get('framebufferMask') else []
    out = Path(os.environ.get('TMPDIR', '/tmp')) / f'{name}-chrome.rgba'
    try:
        printed = subprocess.run([str(screen), '--chrome', str(chrome), '--screen-width', str(width), '--screen-height', str(height),
                                  '--scale', str(scale), *mask, '--out', str(out)],
                                 capture_output=True, text=True, timeout=120, check=True).stdout
        layout = json.loads(printed.strip().splitlines()[-1])
        display = layout['display']
        assert (display['width'], display['height']) == (width, height), (layout, width, height)
        art = out.read_bytes()
        assert len(art) == layout['width'] * layout['height'] * 4, (len(art), layout)

        def alpha(x, y):
            return art[(y * layout['width'] + x) * 4 + 3]

        assert alpha(display['x'] + display['width'] // 2, display['y'] + display['height'] // 2) == 0, layout
        assert alpha(display['x'] // 2, layout['height'] // 2) == 255, layout
    finally:
        out.unlink(missing_ok=True)


class Screen:
    """The screen helper on its own: keeps its latest frame."""

    def __init__(self, udid):
        self.process = subprocess.Popen([str(screen), '--udid', udid], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.hello = None
        self.frame = None
        self.frames = 0
        self.lock = threading.Lock()
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        stream = self.process.stdout
        while True:
            head = stream.read(4)
            if len(head) < 4:
                return
            body = stream.read(struct.unpack('<I', head)[0])
            kind, payload = body[0], body[1:]
            with self.lock:
                if kind == 1:
                    self.hello = json.loads(payload)
                elif kind == 2:
                    self.frame = payload
                    self.frames += 1

    def send(self, **command):
        self.process.stdin.write((json.dumps(command) + '\n').encode())
        self.process.stdin.flush()

    def latest(self):
        with self.lock:
            return self.frame

    def wait(self, found, timeout=20):
        deadline = time.monotonic() + timeout
        while not found():
            assert self.process.poll() is None, self.process.stderr.read().decode()
            assert time.monotonic() < deadline, 'timed out'
            time.sleep(0.05)

    def close(self):
        self.send(cmd='close')
        self.process.stdin.close()
        assert self.process.wait(10) == 0


def changed(before, after):
    """The fraction of pixel bytes that differ between two equally sized frames."""
    assert before[:12] == after[:12], 'frame size changed'
    count = sum(1 for a, b in zip(before[12:], after[12:]) if a != b)
    return count / (len(before) - 12)


def input_check(udid):
    """Home leaves Settings, and a swipe pages the home screen."""
    view = Screen(udid)
    try:
        view.wait(lambda: view.hello is not None)
        assert view.hello['input'] is True, view.hello
        view.send(cmd='stream', width=300, height=650)
        view.wait(lambda: view.frame is not None)
        width, height = struct.unpack('<II', view.latest()[:8])
        assert width <= 300 and height <= 650 and (width == 300 or height == 650), (width, height)
        subprocess.run(['xcrun', 'simctl', 'launch', udid, 'com.apple.Preferences'], check=True, timeout=60)
        time.sleep(3)
        settings = view.latest()
        view.send(cmd='button', name='home')
        time.sleep(2)
        home = view.latest()
        assert changed(settings, home) > 0.2, changed(settings, home)
        view.send(cmd='touch', phase='down', x=0.8, y=0.5)
        for step in range(1, 9):
            time.sleep(0.016)
            view.send(cmd='touch', phase='move', x=0.8 - 0.6 * step / 8, y=0.5)
        view.send(cmd='touch', phase='up', x=0.2, y=0.5)
        time.sleep(1.5)
        assert changed(home, view.latest()) > 0.03, changed(home, view.latest())
    finally:
        if view.process.poll() is None:
            view.close()


udid = None
try:
    runtimes = call('runtimes')['runtimes']
    assert runtimes, 'No iOS runtime is installed; run xcodebuild -downloadPlatform iOS'
    runtime = max(runtimes, key=lambda item: [int(part) for part in item['version'].split('.')])
    kind = next(item for item in runtime['types'] if item['name'].startswith('iPhone'))
    created = call('create', '--name', name, '--type', kind['identifier'], '--runtime', runtime['identifier'])
    udid = created['udid']
    call('create', '--name', name, '--type', kind['identifier'], '--runtime', runtime['identifier'], succeeds=False)
    call('delete', '--udid', udid, succeeds=False)
    call('start', '--udid', udid)
    simulator = next(item for item in call('list')['simulators'] if item['udid'] == udid)
    assert simulator['state'] == 'Booted' and simulator['name'] == name, simulator
    call('delete', '--udid', udid, '--yes', succeeds=False)
    display_check(udid)
    chrome_check(kind['identifier'])
    input_check(udid)
    call('stop', '--udid', udid)
    call('delete', '--udid', udid, '--yes')
    assert all(item['udid'] != udid for item in call('list')['simulators'])
    udid = None
    print('PASS: real simulator create with duplicate protection, headless start, embedded display frames and terminal '
          'restore, Home and swipe input, stop, and confirmed deletion')
finally:
    if udid:
        subprocess.run(['xcrun', 'simctl', 'shutdown', udid], capture_output=True, timeout=120)
        subprocess.run(['xcrun', 'simctl', 'delete', udid], capture_output=True, timeout=120)
