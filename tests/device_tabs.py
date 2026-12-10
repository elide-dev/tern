"""Device panes and tabs, in real Tern with the Elide plugin: a device pane a run opens in a tab
that is not on screen opens there without switching to it; a run that lands on a device another
tab shows leaves that device's pane in its tab; Run skips a device another tab shows, and asks
before deploying to the project's own emulator when another tab shows it; the offer to stop
an emulator whose pane closed lists the last answer first; and a marker for a simulator `simctl`
does not list opens no pane. The runtime and the Android helper are stand-ins that answer like
the real ones; the helper's display only titles its pane."""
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
out = root / '.dev/scratch/device-tabs-test'
out.mkdir(parents=True, exist_ok=True)

with tempfile.TemporaryDirectory(prefix='tdt-', dir='/tmp') as temporary:
    state = Path(temporary).resolve()
    droid = state / 'droid'
    droid.mkdir()
    (droid / 'elide.pkl').write_text('amends "elide:project.pkl"\nname = "droid"\nandroid { namespace = "com.example" }\n')

    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(root / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    # The runtime: answers the plugin's probes, has one application, then prints its arguments and
    # stays alive so the run can be read from `ps`.
    fake_runtime = state / 'fake-elide'
    fake_runtime.write_text('''#!/bin/sh
case "$*" in
  *--help-all*) printf 'Commands:\\n  tern          Host a native Tern surface\\n'; exit 0 ;;
  *run*--help*) exit 0 ;;
  *build*--inspect*) printf '1 task available:\\n\\n  android-run-app   Install and launch app\\n'; exit 0 ;;
esac
echo "fake-elide $*"
sleep 300
''')
    fake_runtime.chmod(0o755)
    # The Android helper: the AVDs in `avds.json`, no phone. `display` titles its pane as the real
    # one does (`NAME · SERIAL`) and stays; every other call is logged.
    avds = state / 'avds.json'
    helper_log = state / 'helper.log'
    fake_helper = state / 'fake-android'
    fake_helper.write_text('''#!/usr/bin/env python3
import json, sys, time
arguments = sys.argv[1:]
def value(flag):
    return arguments[arguments.index(flag) + 1] if flag in arguments else None
if arguments[0] == 'display':
    title = (value('--name') or '') + ' · ' + (value('--serial') or 'emulator-5560')
    sys.stdout.write('\\x1b]2;' + title + '\\x07')
    sys.stdout.flush()
    time.sleep(300)
    sys.exit(0)
with open(%r, 'a') as log:
    log.write(' '.join(arguments) + '\\n')
if arguments[0] == 'list':
    print(json.dumps({'project': {'root': value('--root') or %r, 'name': 'droid', 'avd': 'droid'}, 'sdk': '/sdk',
                      'avds': json.load(open(%r)), 'devices': []}))
elif arguments[0] == 'wait':
    print(json.dumps({'serial': value('--serial')}))
elif arguments[0] == 'stop':
    print(json.dumps({'message': 'Stopped.'}))
else:
    print('{}')
''' % (str(helper_log), str(droid), str(avds)))
    fake_helper.chmod(0o755)

    def emulators(*running):
        """`running` AVDs as `(name, serial)`; the project's `droid` is always listed."""
        listed = [{'name': name, 'serial': serial, 'state': 'running', 'embeddable': True} for name, serial in running]
        if not any(name == 'droid' for name, _ in running):
            listed.append({'name': 'droid', 'state': 'stopped'})
        avds.write_text(json.dumps(listed))

    emulators(('Other', 'emulator-5554'))
    # An iOS project, and the iOS helper: two booted simulators. `display` titles its pane as the
    # real one does (`NAME · <first 8 UDID digits>`).
    apple = state / 'apple'
    apple.mkdir()
    (apple / 'elide.pkl').write_text('amends "elide:project.pkl"\nname = "apple"\nios { bundleId = "com.example" }\n')
    held_udid, free_udid = 'AAAAAAAA-0000-0000-0000-000000000001', 'BBBBBBBB-0000-0000-0000-000000000002'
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
    print(json.dumps({'simulators': [
        {'udid': %r, 'name': 'Phone A', 'state': 'Booted', 'runtime': 'iOS 26', 'type': 'iPhone'},
        {'udid': %r, 'name': 'Phone B', 'state': 'Booted', 'runtime': 'iOS 26', 'type': 'iPhone'}], 'devices': []}))
else:
    print('{}')
''' % (held_udid, free_udid))
    fake_ios.chmod(0o755)
    (package / 'config.json').write_text(json.dumps({'broker': str(root / 'dist/elide-tern-broker'),
                                                      'runtime': str(fake_runtime), 'android': str(fake_helper),
                                                      'ios': str(fake_ios)}))
    fixture_root = state / 'crates/tern'
    (fixture_root / 'goldens').mkdir(parents=True)
    socket = state / 'control.sock'
    environment = {**os.environ, 'STENCIL_FIXTURE_ROOT': str(fixture_root),
                   'TERN_DAEMON_SOCKET': str(state / 'daemon.sock'), 'TERN_CONFIG_DIR': config_dir(state / 'config')}
    # The plugin's data directory, where Elide's markers go (ELIDE_ANDROID_EMULATOR_ANNOUNCE).
    started = state / 'config/plugin-data/elide/android/started'
    with (out / 'tern.log').open('w') as log:
        subprocess.run(['tern', 'plugin', 'link', str(package)], env=environment, check=True, stdout=log, stderr=log)
        daemon = subprocess.Popen(daemon_command(state / 'daemon.sock'), env=environment, stdout=log, stderr=log)
        # A window, not `tern serve`: the plugin claims Elide's markers on a timer, which serve
        # does not keep running.
        server = subprocess.Popen(['tern', '--control', str(socket), '--out', str(out), '--dir', str(droid)],
                                  env=environment, stdout=log, stderr=log)

        def ctl(command, *values):
            result = subprocess.run(['tern', 'ctl', '--control', str(socket), command,
                                     *(json.dumps(str(value), ensure_ascii=False) for value in values)],
                                    capture_output=True, text=True, timeout=30)
            reply = json.loads(result.stdout)
            assert reply.get('ok'), reply
            return reply

        def wait(predicate, seconds=30, what='Tern did not settle'):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                result = predicate()
                if result:
                    return result
                time.sleep(.1)
            (out / 'failed-state.json').write_text(json.dumps(ctl('state'), indent=2, ensure_ascii=False))
            raise AssertionError(what + '; see ' + str(out))

        def claimed(marker, what):
            """Waits for the plugin to claim (delete) Elide's `marker`. Its watcher is a window timer, and
            a live window can run its timers many seconds late while no input reaches it (up to 11 s
            seen, after a pane opened). Each check first sends a control request, which wakes the
            window as input would; a test that only watches files would wait out the stall."""
            wait(lambda: ctl('state') and not marker.exists(), 10, what)

        def lua(expression):
            marker = 'device-tabs-' + str(uuid.uuid4()) + ':'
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

        def panes():
            """Every pane: `{pane, tab, title}`."""
            return lua('(function() local t = {} for _, p in cx.session:panes() do '
                       'table.insert(t, {pane = p.pane, tab = p.tab, title = p.title}) end return t end)()')

        def focused_tab():
            return lua('cx.session:tab_of(cx.session:focused())')

        def titled(title):
            return [p for p in panes() if p['title'] == title]

        def announce(name, serial, pane):
            """The marker Elide leaves once a command in `pane` settled on emulator `serial`."""
            started.mkdir(parents=True, exist_ok=True)
            (started / (name + '.json.tmp')).write_text(json.dumps(
                {'name': name, 'serial': serial, 'pane': pane, 'sdk': '/sdk', 'time': int(time.time())}))
            (started / (name + '.json.tmp')).rename(started / (name + '.json'))

        def picker():
            return ctl('state').get('picker') or {}

        def runs():
            listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
            prefix = str(fake_runtime) + ' --ignore-version run '
            # A window runs the command through its shell: the shell's line names it too.
            return sorted({line.split(prefix, 1)[1].strip().strip('\'"') for line in listing.splitlines() if prefix in line})

        try:
            wait(socket.exists)
            wait(lambda: (ctl('state').get('focused') or {}).get('prompt'), what='no shell started')
            home = lua('cx.session:focused()')
            home_tab = focused_tab()

            # 1. A run in a tab that is not on screen: its device pane opens in that tab, and the
            # tab on screen stays.
            agent = lua('cx.layout:new_tab({cwd = ' + json.dumps(str(droid)) + '})')
            agent_tab = lua('cx.session:tab_of(' + str(agent) + ')')
            assert agent_tab != home_tab
            lua('{cx.layout:focus(' + str(home) + ')}')
            assert focused_tab() == home_tab
            announce('Other', 'emulator-5554', agent)
            shown = wait(lambda: titled('Other · emulator-5554'), 30, 'no device pane for Other')
            assert [p['tab'] for p in shown] == [agent_tab], shown
            time.sleep(1)
            assert focused_tab() == home_tab, 'the device pane switched tabs'
            assert lua('cx.session:focused()') == home
            print('PASS: a device pane opens in its run\'s tab without switching to it', flush=True)

            # 2. A run on screen that lands on the device another tab shows: its pane stays there.
            announce('Other', 'emulator-5554', home)
            claimed(started / 'Other.json', 'the marker was not claimed')
            time.sleep(3)
            shown = titled('Other · emulator-5554')
            assert [p['tab'] for p in shown] == [agent_tab], shown
            assert focused_tab() == home_tab
            print('PASS: a run does not take the device pane of another tab', flush=True)

            # 3. Run skips the emulator another tab shows: the project's AVD starts for it instead.
            helper_log.write_text('')
            ctl('plugins', 'run', 'plugin.elide.run')
            assert wait(runs, 30, 'Run did not start') == ['--emulator'], runs()
            assert 'start --json --sdk /sdk --name droid --held' in helper_log.read_text(), helper_log.read_text()
            # The device pane opens once the page is done building; this runtime prints plain output.
            wait(lambda: titled('droid · emulator-5560'), 30, 'no device pane for the started droid')
            subprocess.run(['pkill', '-f', str(fake_runtime) + ' --ignore-version run'])
            wait(lambda: not runs(), 10, 'the run outlived its test')
            for p in titled('droid · emulator-5560'):
                lua('{cx.layout:close(' + str(p['pane']) + ')}')
            print('PASS: Run skips a device another tab shows', flush=True)

            # 4. With the project's own emulator shown in another tab, Run asks first; Cancel runs nothing.
            other = titled('Other · emulator-5554')[0]['pane']
            lua('{cx.layout:close(' + str(other) + ')}')
            # Closing it offers to stop it; the offer has the keyboard until answered.
            wait(lambda: picker().get('selected') == 'Stop emulator Other', 30, 'no offer to stop Other')
            ctl('key', 'ArrowDown')
            wait(lambda: picker().get('selected') == 'Keep the emulator running', 10, 'no keep item')
            ctl('key', 'Enter')
            wait(lambda: not picker(), 10, 'the offer stayed open')
            emulators(('droid', 'emulator-5556'))
            announce('droid', 'emulator-5556', agent)
            wait(lambda: titled('droid · emulator-5556'), 30, 'no device pane for droid')
            lua('{cx.layout:focus(' + str(home) + ')}')
            time.sleep(6)
            ctl('plugins', 'run', 'plugin.elide.run')
            wait(lambda: picker().get('selected') == 'Cancel', 30, 'Run did not ask about droid')
            ctl('shot', 'device-tabs-held')
            ctl('key', 'Enter')
            wait(lambda: not picker(), 10, 'the question stayed open')
            time.sleep(3)
            assert runs() == [], runs()
            print('PASS: Run asks before deploying to its emulator shown in another tab', flush=True)

            # 5. The offer to stop an emulator whose pane closed lists the last answer first.
            time.sleep(6)
            lua('{cx.layout:close(' + str(titled('droid · emulator-5556')[0]['pane']) + ')}')
            wait(lambda: picker().get('selected') == 'Keep the emulator running', 30,
                 'the offer did not list the last answer first')
            assert picker().get('rows') == 2, picker()
            ctl('shot', 'device-tabs-offer')
            ctl('key', 'Escape')
            wait(lambda: not picker(), 10, 'the offer stayed open')
            print('PASS: the offer to stop an emulator lists the last answer first', flush=True)

            # 6. iOS: a simulator another tab shows stays there when a run lands on it, and Run
            # names the other booted simulator, since Elide would take either.
            simulators = state / 'config/plugin-data/elide/ios/started'
            simulators.mkdir(parents=True, exist_ok=True)

            def announce_simulator(pane):
                (simulators / 'A.json.tmp').write_text(json.dumps(
                    {'udid': held_udid, 'name': 'Phone A', 'pane': pane, 'time': int(time.time())}))
                (simulators / 'A.json.tmp').rename(simulators / 'A.json')
            announce_simulator(agent)
            shown = wait(lambda: titled('Phone A · AAAAAAAA'), 30, 'no simulator pane for Phone A')
            assert [p['tab'] for p in shown] == [agent_tab], shown
            assert focused_tab() == home_tab, 'the simulator pane switched tabs'
            announce_simulator(home)
            claimed(simulators / 'A.json', 'the simulator marker was not claimed')
            time.sleep(3)
            shown = titled('Phone A · AAAAAAAA')
            assert [p['tab'] for p in shown] == [agent_tab], shown
            assert focused_tab() == home_tab
            time.sleep(6)
            terminal = lua('cx.layout:split(' + str(home) + ', "down", {cwd = ' + json.dumps(str(apple)) + '})')
            lua('{cx.layout:focus(' + str(terminal) + ')}')
            time.sleep(1)
            ctl('plugins', 'run', 'plugin.elide.run')
            assert wait(runs, 30, 'the iOS Run did not start') == ['--device=' + free_udid], runs()
            print('PASS: iOS runs leave a simulator another tab shows alone', flush=True)

            # 7. A marker for a simulator `simctl` does not list (a unit test's made-up one) is
            # claimed and opens nothing.
            ghost = '66666666-7777-8888-9999-AAAAAAAAAAAA'
            (simulators / 'G.json.tmp').write_text(json.dumps(
                {'udid': ghost, 'name': 'elide-app', 'pane': agent, 'time': int(time.time())}))
            (simulators / 'G.json.tmp').rename(simulators / 'G.json')
            claimed(simulators / 'G.json', 'the unknown simulator marker was not claimed')
            # The plugin's `simctl list` answers in a process callback, which may also run late: each
            # look wakes the window, so one that opens a pane does so within these 5 s.
            for _ in range(10):
                ghosts = [p for p in panes() if p['title'].startswith('elide-app')]
                assert not ghosts, ghosts
                time.sleep(.5)
            print('PASS: a marker for an unknown simulator opens no pane', flush=True)
            assert 'plugin style sheet has errors' not in (out / 'tern.log').read_text()
        finally:
            subprocess.run(['pkill', '-f', str(fake_runtime)])
            subprocess.run(['pkill', '-f', str(fake_helper)])
            subprocess.run(['pkill', '-f', str(fake_ios)])
            for process in [server, daemon]:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
