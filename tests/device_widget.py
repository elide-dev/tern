"""The devices widget, in real Tern with the Elide plugin: its chip names the device the next run
uses, its card lists both platforms with the device manager's buttons drawn as icons
(`styles/devices.css`), a card button reaches the helper, the last run Elide announced picks the
platform shown, and the last row opens the manager. The Android and iOS helpers are stand-ins that
answer like the real ones."""
import json
import os
import shutil
import subprocess
import tempfile
import time
import uuid
from pathlib import Path
from tern_config import config_dir, daemon_command

root = Path(__file__).resolve().parents[1]
out = root / '.dev/scratch/device-widget-test'
out.mkdir(parents=True, exist_ok=True)

with tempfile.TemporaryDirectory(prefix='tdw-', dir='/tmp') as temporary:
    state = Path(temporary).resolve()
    home_dir = state / 'home'
    home_dir.mkdir()
    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(root / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    # The Android helper: the AVDs in `avds.json`, no phone; `stop` stops one there. `display` titles
    # its pane as the real one does (`NAME · SERIAL`) and stays; every other call is logged.
    avds = state / 'avds.json'
    helper_log = state / 'helper.log'
    helper_log.write_text('')
    fake_helper = state / 'fake-android'
    fake_helper.write_text('''#!/usr/bin/env python3
import json, sys, time
arguments = sys.argv[1:]
def value(flag):
    return arguments[arguments.index(flag) + 1] if flag in arguments else None
if arguments[0] == 'display':
    sys.stdout.write('\\x1b]2;' + (value('--name') or '') + ' · ' + (value('--serial') or 'emulator-5560') + '\\x07')
    sys.stdout.flush()
    time.sleep(300)
    sys.exit(0)
with open(%r, 'a') as log:
    log.write(' '.join(arguments) + '\\n')
listed = json.load(open(%r))
if arguments[0] == 'list':
    print(json.dumps({'sdk': '/sdk', 'avds': listed, 'devices': []}))
elif arguments[0] == 'stop':
    for avd in listed:
        if avd['name'] == value('--name'):
            avd.pop('serial', None)
            avd.pop('embeddable', None)
            avd['state'] = 'stopped'
    json.dump(listed, open(%r, 'w'))
    print(json.dumps({'message': 'Stopped.'}))
else:
    print('{}')
''' % (str(helper_log), str(avds), str(avds)))
    fake_helper.chmod(0o755)
    avds.write_text(json.dumps([{'name': 'Other', 'serial': 'emulator-5554', 'state': 'running', 'embeddable': True},
                                {'name': 'droid', 'state': 'stopped'}]))
    # The iOS helper: the simulators in `sims.json`. `display` titles its pane as the real one does.
    sims = state / 'sims.json'
    phone_a = 'AAAAAAAA-0000-0000-0000-000000000001'
    sims.write_text(json.dumps([
        {'udid': phone_a, 'name': 'Phone A', 'state': 'Booted', 'runtime': 'iOS 26', 'type': 'iPhone'},
        {'udid': 'BBBBBBBB-0000-0000-0000-000000000002', 'name': 'Phone B', 'state': 'Shutdown',
         'runtime': 'iOS 26', 'type': 'iPhone'}]))
    fake_ios = state / 'fake-ios'
    fake_ios.write_text('''#!/usr/bin/env python3
import json, sys, time
arguments = sys.argv[1:]
if arguments[0] == 'display':
    udid = arguments[arguments.index('--udid') + 1]
    sys.stdout.write('\\x1b]2;' + arguments[arguments.index('--name') + 1] + ' · ' + udid[:8] + '\\x07')
    sys.stdout.flush()
    time.sleep(300)
elif arguments[0] == 'list':
    print(json.dumps({'simulators': json.load(open(%r)), 'devices': []}))
else:
    print('{}')
''' % str(sims))
    fake_ios.chmod(0o755)
    (package / 'config.json').write_text(json.dumps({'broker': str(root / 'dist/elide-tern-broker'),
                                                      'android': str(fake_helper), 'ios': str(fake_ios)}))
    fixture_root = state / 'crates/tern'
    (fixture_root / 'goldens').mkdir(parents=True)
    socket = state / 'control.sock'
    environment = {**os.environ, 'STENCIL_FIXTURE_ROOT': str(fixture_root),
                   'TERN_DAEMON_SOCKET': str(state / 'daemon.sock'), 'TERN_CONFIG_DIR': config_dir(state / 'config')}
    data = state / 'config/plugin-data/elide'
    with (out / 'tern.log').open('w') as log:
        subprocess.run(['tern', 'plugin', 'link', str(package)], env=environment, check=True, stdout=log, stderr=log)
        daemon = subprocess.Popen(daemon_command(state / 'daemon.sock'), env=environment, stdout=log, stderr=log)
        # A window, not `tern serve`: the plugin lists and claims Elide's markers on a timer, which
        # serve does not keep running.
        server = subprocess.Popen(['tern', '--control', str(socket), '--out', str(out), '--dir', str(home_dir)],
                                  env=environment, stdout=log, stderr=log)

        # Selectors and scenario words go as they are; text is quoted for the scenario parser.
        BARE = {'tree', 'key', 'tab', 'widgets', 'plugins', 'shot'}

        def ctl(command, *values):
            result = subprocess.run(['tern', 'ctl', '--control', str(socket), command,
                                     *(str(value) if command in BARE else json.dumps(str(value), ensure_ascii=False)
                                       for value in values)],
                                    capture_output=True, text=True, timeout=30)
            reply = json.loads(result.stdout)
            assert reply.get('ok'), reply
            return reply

        def nodes(selector):
            return ctl('tree', selector).get('nodes') or []

        def texts(selector):
            return [node.get('text') or '' for node in nodes(selector)]

        def wait(predicate, seconds=30, what='Tern did not settle'):
            """Each check sends a control request, which wakes the window's timers as input would."""
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                result = predicate()
                if result:
                    return result
                time.sleep(.2)
            (out / 'failed-state.json').write_text(json.dumps(ctl('state'), indent=2, ensure_ascii=False))
            raise AssertionError(what + '; see ' + str(out))

        def lua(expression):
            marker = 'device-widget-' + str(uuid.uuid4()) + ':'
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

        def chip():
            return texts('#widgetbar .wg[data-widget="elide/devices"]')

        def announce(platform, name, marker):
            directory = data / platform / 'started'
            directory.mkdir(parents=True, exist_ok=True)
            (directory / (name + '.json.tmp')).write_text(json.dumps(marker))
            (directory / (name + '.json.tmp')).rename(directory / (name + '.json'))

        try:
            wait(socket.exists)
            wait(lambda: (ctl('state').get('focused') or {}).get('prompt'), what='no shell started')
            home = lua('cx.session:focused()')

            # 1. Placed in the bar, the chip names the one attached device.
            ctl('widgets', 'set', 'cwd', 'spacer', 'elide/devices')
            wait(lambda: chip() == ['Other'], 40, 'the chip does not name Other: ' + repr(chip()))
            print('PASS: the chip names the one attached device', flush=True)

            # 2. A click opens the card: the next run, each platform with its devices and their
            # buttons, then refresh and the manager; the plugin's sheet widens it and draws icons.
            def rows():
                return texts('.wgc-plugin-row')

            def card():
                """Opens the widget's card, unless it is open."""
                if not rows():
                    ctl('click', ".wg[data-widget='elide/devices']")
                return wait(rows, 10, 'the card did not open')

            card()
            want = ['Next runOther · running', 'Android2 virtual, 1 runningCreate', 'OtherrunningShowStop',
                    'droidstoppedStart', 'iOS2 simulators, 1 bootedCreate', 'Phone AbootedShowStop',
                    'Phone BshutdownStart', 'Device managerRefreshDevice manager']
            wait(lambda: rows() == want, 20, 'the card shows ' + repr(rows()))
            width = nodes('.wgc')[0]['rect'][2]
            buttons = [node['rect'][2] for node in nodes('.wgc-plugin-act')]
            assert width == 380 and buttons == [24] * 10, ('the sheet does not apply', width, buttons)
            time.sleep(1)
            ctl('shot', 'device-widget-card')
            print('PASS: the card lists both platforms with icon buttons', flush=True)

            # 3. Stop on Other reaches the helper; the card and the chip follow.
            ctl('click', '.wgc-plugin-row:nth-of-type(3) .wgc-plugin-act:nth-of-type(2)')
            wait(lambda: 'stop --json --name Other --serial emulator-5554' in helper_log.read_text(), 20,
                 'Stop did not reach the helper: ' + helper_log.read_text())
            wait(lambda: chip() == ['No device'], 20, 'the chip is ' + repr(chip()))
            wait(lambda: card()[:3] == ["Next runThe project's emulator", 'Android2 virtualCreate', 'OtherstoppedStart'],
                 20, 'the card did not follow the stop: ' + repr(rows()))
            print("PASS: the card runs the manager's actions", flush=True)

            # 4. A run on an iOS simulator: the widget shows iOS first.
            announce('ios', 'A', {'udid': phone_a, 'name': 'Phone A', 'pane': home, 'time': int(time.time())})
            wait(lambda: chip() == ['Phone A'], 30, 'the chip is ' + repr(chip()))
            wait(lambda: card()[:2] == ['Next runPhone A · booted', 'iOS2 simulators, 1 bootedCreate'], 20,
                 'the card shows ' + repr(rows()))
            print("PASS: the last run's platform is shown", flush=True)

            # 5. A later run on an Android emulator: the widget shows Android again.
            avds.write_text(json.dumps([{'name': 'Other', 'state': 'stopped'},
                                        {'name': 'droid', 'serial': 'emulator-5556', 'state': 'running',
                                         'embeddable': True}]))
            time.sleep(2)
            announce('android', 'droid', {'name': 'droid', 'serial': 'emulator-5556', 'pane': home, 'sdk': '/sdk',
                                          'time': int(time.time())})
            wait(lambda: chip() == ['droid'], 30, 'the chip is ' + repr(chip()))
            wait(lambda: card()[:2] == ['Next rundroid · running', 'Android2 virtual, 1 runningCreate'], 20,
                 'the card shows ' + repr(rows()))
            print('PASS: a later Android run switches the platform back', flush=True)

            # 6. The last row's second button opens the device manager.
            card()
            ctl('click', '.wgc-plugin-row:nth-of-type(8) .wgc-plugin-act:nth-of-type(2)')
            wait(lambda: nodes('[data-role="android-summary"]'), 20, 'the device manager did not open')
            print('PASS: the card opens the device manager', flush=True)

            text = (out / 'tern.log').read_text()
            assert 'plugin style sheet has errors' not in text
            assert 'widget devices failed' not in text, 'the widget failed to render; see ' + str(out)
        finally:
            subprocess.run(['pkill', '-f', str(fake_helper)])
            subprocess.run(['pkill', '-f', str(fake_ios)])
            for process in [server, daemon]:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
