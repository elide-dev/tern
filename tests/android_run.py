"""An Elide run in an Android project, in real Tern with the Elide plugin: new shells name the
plugin's helper as Elide's emulator launcher, so the emulator starts without a window, and Elide
announces the emulator it settled on; the plugin opens that device's pane beside the terminal, even
though the run goes through a wrapper script no command-line match would recognize. A second run,
on the emulator already running, opens its pane again, and a run on a connected phone (the
emulator reached over TCP) opens that phone's mirrored pane."""
import argparse
import json
import os
import shlex
import shutil
import subprocess
import tempfile
import time
import uuid
from pathlib import Path
from tern_config import config_dir, daemon_command, run_ended

parser = argparse.ArgumentParser()
parser.add_argument('--runtime', required=True)
parser.add_argument('--project', required=True)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
out = root / '.dev/scratch/android-run-test'
out.mkdir(parents=True, exist_ok=True)
runtime = str(Path(args.runtime).resolve())
project = Path(args.project).resolve()
helper = str(root / 'dist/elide-tern-android')
tern = shutil.which('tern')
assert tern, 'tern is not on PATH'


def helper_json(*arguments):
    result = subprocess.run([helper, *arguments, '--json'], capture_output=True, text=True, timeout=300)
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def ps():
    return subprocess.check_output(['ps', '-axo', 'args'], text=True).splitlines()


listed = helper_json('list', '--root', str(project), '--runtime', runtime)
avd = listed['project']['avd']
adb = str(Path(listed['sdk']) / 'platform-tools' / 'adb')
if any(entry['name'] == avd and entry.get('serial') for entry in listed.get('avds', [])):
    subprocess.run([helper, 'stop', '--name', avd], check=True, timeout=120)

with tempfile.TemporaryDirectory(prefix='tar-', dir='/tmp') as temporary:
    state = Path(temporary)
    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(root / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    (package / 'bin').mkdir()
    installed = package / 'bin/elide-tern-android'
    # As in the release archive: the helper runs the broker beside it.
    for name in ['elide-tern-android', 'elide-tern-broker']:
        shutil.copy2(root / 'dist' / name, package / 'bin' / name)
    (package / 'config.json').write_text(json.dumps({'runtime': runtime}))
    fixture_root = state / 'crates/tern'
    (fixture_root / 'goldens').mkdir(parents=True)
    socket = state / 'control.sock'
    environment = {**os.environ, 'STENCIL_FIXTURE_ROOT': str(fixture_root),
                   'TERN_DAEMON_SOCKET': str(state / 'daemon.sock'), 'TERN_CONFIG_DIR': config_dir(state / 'config')}
    with (out / 'tern.log').open('w') as log:
        subprocess.run([tern, 'plugin', 'link', str(package)], env=environment, check=True, stdout=log, stderr=log)
        daemon = subprocess.Popen(daemon_command(state / 'daemon.sock'), env=environment,
                                  stdout=log, stderr=log)
        # A window, not `tern serve`: serve runs its shells itself, without the daemon, and the
        # `spawn` hook that names the launcher runs only for the daemon's shells.
        server = subprocess.Popen([tern, '--control', str(socket), '--out', str(out), '--dir', str(project)],
                                  env=environment, stdout=log, stderr=log)

        def ctl(command, *values):
            result = subprocess.run([tern, 'ctl', '--control', str(socket), command,
                                     *(str(v) if command == 'tree' else json.dumps(str(v), ensure_ascii=False)
                                       for v in values)], capture_output=True, text=True, timeout=30)
            reply = json.loads(result.stdout)
            assert reply.get('ok'), reply
            return reply

        def nodes(selector):
            return ctl('tree', selector).get('nodes') or []

        def wait(predicate, seconds=30, what='Tern did not settle'):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                result = predicate()
                if result:
                    return result
                time.sleep(.2)
            (out / 'failed-state.json').write_text(json.dumps(ctl('state'), indent=2, ensure_ascii=False))
            raise AssertionError(what + '; see ' + str(out))

        def run(line, predicate, seconds, what):
            """Types `line` and waits for `predicate`, but no longer than the run goes on: a failed
            build must not leave the window idle until the timeout."""
            before = (ctl('state').get('focused') or {}).get('last')
            ctl('run', line)

            def reached():
                result = predicate()
                if not result:
                    ended = run_ended(ctl('state'), before)
                    if ended:
                        ctl('shot', 'run-ended')
                        raise AssertionError(what + ': ' + ended + '; see ' + str(out))
                return result
            return wait(reached, seconds, what)

        def lua(expression):
            marker = 'android-run-' + str(uuid.uuid4()) + ':'
            ctl('carly', 'lua', 'print(' + json.dumps(marker) + '..tern.json.encode(' + expression + '))')

            def completed():
                value = ctl('state').get('carly', {}).get('last_tool')
                if value and value.get('error'):
                    raise AssertionError(value)
                return value if value and marker in value.get('text', '') else None
            result = wait(completed)
            line = next(line for line in result['text'].splitlines() if line.startswith(marker))
            ctl('carly', 'close')
            return json.loads(line[len(marker):])

        def keep(offer, label):
            """Answers the plugin's offer to stop a device whose pane closed (its first item,
            `offer`) with `label` instead. Until answered, the offer has the keyboard."""
            def selected():
                return (ctl('state').get('picker') or {}).get('selected')
            wait(lambda: selected() == offer, 60, 'no offer: ' + offer)
            ctl('key', 'ArrowDown')
            wait(lambda: selected() == label, 10, 'the offer has no item: ' + label)
            ctl('key', 'Enter')
            wait(lambda: not ctl('state').get('picker'), 10, 'the offer stayed open')

        phone = None
        try:
            wait(socket.exists)
            # The window's first shell takes a moment to reach its prompt.
            wait(lambda: (ctl('state').get('focused') or {}).get('prompt'), what='no shell started')
            # 1. A new shell names the helper as Elide's emulator launcher.
            launcher = state / 'launcher'
            ctl('run', 'printenv ELIDE_ANDROID_EMULATOR_LAUNCHER > ' + shlex.quote(str(launcher)))
            wait(lambda: launcher.exists() and launcher.read_text().strip(), what='printenv wrote nothing')
            named_launcher = json.loads(launcher.read_text())
            assert named_launcher == ['/usr/bin/env', 'ELIDE_SURFACE=off', 'ELIDE_TERN_SURFACE=off', runtime,
                                      '--ignore-version', '--no-env', '--no-properties',
                                      str(installed.resolve()), 'start', '--held', '--name'], named_launcher
            announce = state / 'announce'
            ctl('run', 'printenv ELIDE_ANDROID_EMULATOR_ANNOUNCE > ' + shlex.quote(str(announce)))
            wait(lambda: announce.exists() and announce.read_text().strip(), what='printenv wrote nothing')
            assert announce.read_text().strip().endswith('/android/started'), announce.read_text()
            # 2. A run through a wrapper boots the emulator through it and its Run block names the device.
            # `--emulator` takes the project's AVD even beside other running emulators.
            terminal = lua('cx.session:focused()')
            wrapper = state / 'run.sh'
            wrapper.write_text('#!/bin/sh\nexec ' + shlex.join([runtime, 'run', '--emulator']) + '\n')
            wrapper.chmod(0o755)
            prefix = avd + ' · emulator-'

            def named():
                return next((node['text'] for node in nodes('[data-role="run-device"]')
                             if node.get('text', '').startswith(prefix)), None)
            serial = run(shlex.quote(str(wrapper)), named, 600,
                         'the Run block named no device').removeprefix(avd + ' · ')
            # 3. The device pane shows it; the emulator has no window and offers its display.
            def display():
                return any('elide-tern-android display' in row and '--serial ' + serial in row for row in ps())
            wait(display, 120, 'no device pane for ' + serial)
            emulator = next(row for row in ps() if 'qemu-system' in row and '-avd ' + avd in row)
            assert '-no-window' in emulator and '-grpc-use-token' in emulator, emulator
            # 4. The device pane took focus, beside the Run block; its display titles it after the
            # device once it shows the screen.
            device = lua('cx.session:focused()')
            assert device != terminal
            wait(lambda: lua('cx.session:pane(' + str(device) + ').title') == avd + ' · ' + serial, 120,
                 'the device pane did not show ' + serial)
            time.sleep(5)
            shot = ctl('shot', 'android-run')
            # 5. Ctrl-C in the terminal stops the run.
            lua('cx.layout:focus(' + str(terminal) + ')')
            ctl('key', 'ctrl+c')
            wait(lambda: not any('--progress=json' in row and runtime in row for row in ps()), 60,
                 'the run did not stop')
            wait(lambda: any('Stopped' in node.get('text', '') for node in nodes('[data-role="run-status"]')), 30,
                 'the Run block did not say Stopped')
            # 6. With its pane closed and the emulator kept running, a second run adopts that
            # emulator and opens its pane again.
            lua('cx.layout:close(' + str(device) + ')')
            wait(lambda: not display(), 30, 'the device pane did not close')
            keep('Stop emulator ' + avd, 'Keep the emulator running')
            lua('cx.layout:focus(' + str(terminal) + ')')
            run(shlex.quote(str(wrapper)), display, 600, 'no device pane for the running ' + serial)
            assert [row for row in ps() if 'qemu-system' in row and '-avd ' + avd in row] == [emulator], \
                'the second run started another emulator'
            # The device pane took the focus again, and its keys go to the device.
            lua('cx.layout:focus(' + str(terminal) + ')')
            ctl('key', 'ctrl+c')
            wait(lambda: not any('--progress=json' in row and runtime in row for row in ps()), 60,
                 'the second run did not stop')
            # 7. A run on a connected phone opens its mirrored pane too. The emulator reached over
            # TCP is a physical device to adb, Elide and the plugin alike: serial HOST:PORT, no AVD.
            phone = '127.0.0.1:' + str(int(serial.removeprefix('emulator-')) + 1)
            connected = subprocess.run([adb, 'connect', phone], capture_output=True, text=True, timeout=30)
            assert 'connected to ' + phone in connected.stdout, connected.stdout + connected.stderr
            on_phone = state / 'run-phone.sh'
            on_phone.write_text('#!/bin/sh\nexec ' + shlex.join([runtime, 'run', '--device=' + phone]) + '\n')
            on_phone.chmod(0o755)
            lua('cx.layout:focus(' + str(terminal) + ')')
            def mirrored():
                return any('elide-tern-android display' in row and '--serial ' + phone in row for row in ps())
            run(shlex.quote(str(on_phone)), mirrored, 600, 'no device pane for the phone ' + phone)
            assert not any('qemu-system' in row and '-avd ' + avd in row for row in ps()
                           if row != emulator), 'the phone run started an emulator'
            titles = 'local t = {} for _, p in cx.session:panes() do table.insert(t, p.title or "") end return t'
            # The display titles its pane after the phone (`NAME · SERIAL`) once it shows the screen.
            wait(lambda: any(title == phone or title.endswith(' · ' + phone)
                             for title in lua('(function() ' + titles + ' end)()')), 120,
                 'the device pane did not show ' + phone)
            time.sleep(5)
            phone_shot = ctl('shot', 'android-run-phone')
            ctl('key', 'ctrl+c')
            print('PASS: launcher named in new shells, emulator without a window, device on the run page, '
                  'device pane opened, opened again for the running emulator, and mirrored for a phone',
                  flush=True)
            print('Shot:', shot.get('path') or out, phone_shot.get('path') or out)
        finally:
            for process in [server, daemon]:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            if phone:
                subprocess.run([adb, 'disconnect', phone], capture_output=True, timeout=30)
            subprocess.run([helper, 'stop', '--name', avd], timeout=120)
