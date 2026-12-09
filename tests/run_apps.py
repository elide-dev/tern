"""Run in a project with several applications, in real Tern with the Elide plugin: Run asks which
application to start, offers the last one chosen first, passes it to `elide run`, and starts
nothing when the picker is dismissed. A workspace member offers only its own applications, an
Android project is asked before any device is prepared, and a project with one application is
not asked at all. The runtime and the Android helper are stand-ins that answer like the real ones."""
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
out = root / '.dev/scratch/run-apps-test'
out.mkdir(parents=True, exist_ok=True)

IOS = '''38 tasks available:

  ios-run-app   Install and run 'app' on a booted simulator, else the project's simulator
    --device=<value>   Serial number of the device to install on

  ios-run-simulator-app   Install and run 'app' on the project's simulator

  ios-run-simulator-staff   Install and run 'staff' on the project's simulator

  ios-run-staff   Install and run 'staff' on a booted simulator, else the project's simulator
'''
ANDROID = '''49 tasks available:

  android-run-device-shop   Install and launch 'shop' on a connected device

  android-run-device-staff   Install and launch 'staff' on a connected device

  android-run-emulator-shop   Install and launch 'shop' on the emulator

  android-run-emulator-staff   Install and launch 'staff' on the emulator

  android-run-shop   Install and launch 'shop' on a device
    --device=<value>   Serial number of the device to install on

  android-run-staff   Install and launch 'staff' on a device
'''
WORKSPACE = '''62 tasks across 3 projects:

fleet
  fleet:maven-dependencies   Resolve and download Maven dependencies

phone
  phone:ios-run-app   Install and run 'app' on a booted simulator, else the project's simulator
  phone:ios-run-simulator-app   Install and run 'app' on the project's simulator
  phone:ios-run-kiosk   Install and run 'kiosk' on a booted simulator, else the project's simulator
  phone:ios-run-simulator-kiosk   Install and run 'kiosk' on the project's simulator

tablet
  tablet:ios-run-pad   Install and run 'pad' on a booted simulator, else the project's simulator
  tablet:ios-run-simulator-pad   Install and run 'pad' on the project's simulator
'''
SINGLE = '''12 tasks available:

  ios-run-app   Install and run 'app' on a booted simulator, else the project's simulator

  ios-run-simulator-app   Install and run 'app' on the project's simulator
'''
TESTED = '''23 tasks available:

  android-run-app   Install and launch 'app' on a device

  android-run-device-app   Install and launch 'app' on a connected device

  android-run-emulator-app   Install and launch 'app' on the emulator

  android-run-device-tests   Install and launch 'tests' on a connected device

  android-run-emulator-tests   Install and launch 'tests' on the emulator

  android-run-tests   Install and launch 'tests' on a device

  android-test-tests   Run the instrumented tests of 'tests' on a device
'''

with tempfile.TemporaryDirectory(prefix='ta-', dir='/tmp') as temporary:
    state = Path(temporary).resolve()

    def project(path, manifest, listing, info=None, export=None):
        """A project whose stand-in runtime prints `listing` for `build --inspect` and `export` for
        `project export`."""
        directory = state / path
        directory.mkdir(parents=True)
        (directory / 'elide.pkl').write_text('amends "elide:project.pkl"\n' + manifest)
        (directory / '.listing').write_text(listing)
        if info:
            (directory / '.info').write_text(json.dumps(info))
        if export:
            (directory / '.export').write_text(json.dumps(export))
        return directory

    ios = project('ios', 'name = "ios"\nios { bundleId = "com.example" }\n', IOS)
    project('fleet', 'name = "fleet"\nworkspace { members { "phone"; "tablet" } }\n', WORKSPACE)
    phone = project('fleet/phone', 'name = "phone"\nios { bundleId = "com.example.phone" }\n', WORKSPACE,
                    {'name': 'phone', 'workspace': {'name': 'fleet', 'root': str(state / 'fleet')}})
    droid = project('droid', 'name = "droid"\nandroid { namespace = "com.example" }\n', ANDROID)
    single = project('single', 'name = "single"\nios { bundleId = "com.example.one" }\n', SINGLE)
    tested = project('tested', 'name = "tested"\nandroid { namespace = "com.example.tested" }\n', TESTED)
    # A workspace like `../relay`: a server, an Android app, an iOS app and a library for both.
    shop = project('shop', 'name = "shop"\nworkspace { members { "server"; "ui"; "android"; "ios" } }\n', '',
                   export={'name': 'shop', 'workspace': {'members': ['server', 'ui', 'android', 'ios']},
                           'artifacts': {'dist': {'@type': 'elide.artifacts.Archive'}}})
    project('shop/server', 'name = "server"\njvm { main = "MainKt" }\n', '',
            export={'name': 'server', 'jvm': {'main': 'MainKt'}, 'artifacts': {}})
    project('shop/ui', 'name = "ui"\nandroid {}\nios {}\n', '',
            export={'name': 'ui', 'android': {}, 'ios': {},
                    'artifacts': {'ui': {'@type': 'elide.android.AndroidAar'}, 'ui-ios': {'@type': 'elide.kotlin.Klib'}}})
    project('shop/android', 'name = "android"\nandroid {}\n', "  android-run-app   Install and launch 'app'\n",
            export={'name': 'android', 'android': {}, 'artifacts': {'app': {'@type': 'elide.android.AndroidApk'}}})
    project('shop/ios', 'name = "ios"\nios {}\n', SINGLE,
            export={'name': 'ios', 'ios': {}, 'artifacts': {'app': {'@type': 'elide.ios.IosApp'}}})

    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(root / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    # The runtime: answers the plugin's probes, lists the project's targets only when asked for
    # their keys, then records where it runs, prints its arguments and stays alive so the run can
    # be read from `ps`.
    fake_runtime = state / 'fake-elide'
    fake_runtime.write_text('''#!/bin/sh
case "$*" in
  *--help-all*) printf 'Commands:\\n  tern          Host a native Tern surface\\n'; exit 0 ;;
  *run*--help*) echo "      --surface=<MODE>  Draw the run as a view inside Tern: inline, screen or auto"; exit 0 ;;
  *build*--inspect*) [ "$ELIDE_INSPECT_TASK_KEYS" = 1 ] || exit 3; cat .listing; exit 0 ;;
  *project*info*--format=json*) cat .info; exit ;;
  *project*export*) cat .export 2>/dev/null || echo '{}'; exit 0 ;;
esac
touch .ran
echo "fake-elide $*"
sleep 300
''')
    fake_runtime.chmod(0o755)
    # The Android helper: one phone attached to the project it is asked about; every call is logged.
    helper_log = state / 'helper.log'
    fake_helper = state / 'fake-android'
    fake_helper.write_text('''#!/usr/bin/env python3
import json, sys
arguments = sys.argv[1:]
with open(%r, 'a') as log:
    log.write(arguments[0] + '\\n')
if arguments[0] == 'list':
    where = arguments[arguments.index('--root') + 1]
    print(json.dumps({'project': {'root': where, 'name': 'droid', 'avd': 'droid'}, 'sdk': '/sdk', 'avds': [],
                      'devices': [{'name': 'Pixel', 'serial': 'PHONE1', 'state': 'device'}]}))
elif arguments[0] == 'wait':
    print(json.dumps({'serial': 'PHONE1'}))
else:
    print('{}')
''' % str(helper_log))
    fake_helper.chmod(0o755)
    (package / 'config.json').write_text(json.dumps({'broker': str(root / 'dist/elide-tern-broker'),
                                                      'runtime': str(fake_runtime), 'android': str(fake_helper)}))
    fixture_root = state / 'crates/tern'
    (fixture_root / 'goldens').mkdir(parents=True)
    socket = state / 'control.sock'
    environment = {**os.environ, 'STENCIL_FIXTURE_ROOT': str(fixture_root),
                   'TERN_DAEMON_SOCKET': str(state / 'daemon.sock'), 'TERN_CONFIG_DIR': config_dir(state / 'config')}
    with (out / 'tern.log').open('w') as log:
        subprocess.run(['tern', 'plugin', 'link', str(package)], env=environment, check=True, stdout=log, stderr=log)
        daemon = subprocess.Popen(daemon_command(state / 'daemon.sock'), env=environment, stdout=log, stderr=log)
        server = subprocess.Popen(['tern', 'serve', '--control', str(socket), '--out', str(out), '--dir', str(state)],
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

        def lua(expression):
            marker = 'run-apps-' + str(uuid.uuid4()) + ':'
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

        def runs():
            """The arguments of every `elide run` the plugin has started and that still runs."""
            listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
            prefix = str(fake_runtime) + ' --ignore-version run '
            return [line.split(prefix, 1)[1].strip() for line in listing.splitlines() if prefix in line]

        def picker():
            return ctl('state').get('picker') or {}

        def run_in(directory):
            """Asks for Run from a terminal in `directory`; returns the pane the terminal is in."""
            pane = lua('cx.layout:split(cx.session:focused(), "down", {cwd = ' + json.dumps(str(directory)) + '})')
            ctl('plugins', 'run', 'plugin.elide.run')
            return pane

        def run_again(pane):
            """Asks for Run again from the terminal `pane`."""
            lua('{cx.layout:focus(' + str(pane) + ')}')
            ctl('plugins', 'run', 'plugin.elide.run')

        def settle(*panes):
            """Ends the started runs and closes `panes`. A launch's split can overrun the plugin's
            500 ms callback budget under `tern serve`, pausing its process callbacks for 5 s
            (docs/architecture.md): the next Run waits on a probe, so let the pause pass."""
            subprocess.run(['pkill', '-f', str(fake_runtime) + ' --ignore-version run'])
            wait(lambda: not runs(), 10, 'a run outlived its test')
            for pane in panes:
                lua('{cx.layout:close(' + str(pane) + ')}')
            time.sleep(6)

        def offered(row, seconds=30):
            """Waits for the app picker with `row` selected: an application's name, then its platform."""
            return wait(lambda: picker().get('selected') == row and picker(), seconds, 'no app picker offering ' + row)

        def choose(row, first):
            """Waits for the app picker with `first` selected, moves to `row` and takes it."""
            offered(first)
            for _ in range(4):
                if picker().get('selected') == row:
                    break
                ctl('key', 'ArrowDown')
                time.sleep(.2)
            assert picker().get('selected') == row, picker()
            ctl('key', 'Enter')
            wait(lambda: not picker(), 10, 'the app picker stayed open')

        try:
            wait(socket.exists)
            ctl('plugins', 'fixtures')

            # Several iOS applications: the picker, then `elide run <application>`.
            terminal = run_in(ios)
            assert offered('appiOS')['rows'] == 2, picker()
            ctl('shot', 'run-apps-picker')
            choose('staffiOS', 'appiOS')
            assert wait(lambda: runs(), 30, 'the chosen application did not run') == ['--surface=screen staff'], runs()
            settle()
            # Asked again, the last choice comes first; dismissing the picker starts nothing, and
            # leaves Run free to be asked again.
            run_again(terminal)
            offered('staffiOS')
            ctl('key', 'Escape')
            wait(lambda: not picker(), 10, 'the app picker stayed open')
            time.sleep(3)
            assert runs() == [], runs()
            run_again(terminal)
            choose('appiOS', 'staffiOS')
            assert wait(lambda: runs(), 30, 'Run stayed blocked after a dismissed picker') == ['--surface=screen app'], runs()
            settle(terminal)
            print('PASS: several iOS applications ask which one runs, remember it, and a dismissed picker runs nothing',
                  flush=True)

            # A workspace member: only its own applications, by artifact name.
            terminal = run_in(phone)
            assert offered('appiOS')['rows'] == 2, picker()
            choose('kioskiOS', 'appiOS')
            assert wait(lambda: runs(), 30, "the member's application did not run") == ['--surface=screen kiosk'], runs()
            settle(terminal)
            print("PASS: a workspace member offers its own applications, not another member's", flush=True)

            # Android: the application is asked before a device is prepared, and both reach the run.
            terminal = run_in(droid)
            offered('shopAndroid')
            assert helper_log.read_text().split() == ['list'], helper_log.read_text()
            choose('staffAndroid', 'shopAndroid')
            assert wait(lambda: runs(), 30, 'the Android application did not run') == [
                '--surface=screen --device=PHONE1 staff'], runs()
            assert helper_log.read_text().split() == ['list', 'wait'], helper_log.read_text()
            settle(terminal)
            print('PASS: an Android project asks for the application before preparing its device', flush=True)

            # One application: nothing to ask.
            terminal = run_in(single)
            assert wait(lambda: runs(), 30, 'a project with one application did not run') == ['--surface=screen'], runs()
            assert not picker(), picker()
            settle(terminal)
            print('PASS: a project with one application runs without a picker', flush=True)

            # An application and its declared test APK: Elide runs the application without asking,
            # so Run does not ask either.
            terminal = run_in(tested)
            assert wait(lambda: runs(), 30, 'an application beside its test APK did not run') == [
                '--surface=screen --device=PHONE1'], runs()
            assert not picker(), picker()
            settle(terminal)
            print('PASS: an application beside its test APK runs without a picker', flush=True)

            # A workspace root with several projects to run: Run asks which, never offers the
            # library, and runs the chosen one in its own directory; an Android one gets its device.
            terminal = run_in(shop)
            assert offered('serverJVM')['rows'] == 3, picker()
            ctl('shot', 'run-apps-workspace')
            choose('iosiOS', 'serverJVM')
            assert wait(lambda: runs(), 30, 'the chosen member did not run') == ['--surface=screen'], runs()
            assert (shop / 'ios/.ran').exists() and not (shop / '.ran').exists(), 'ran outside the member'
            settle()
            run_again(terminal)
            choose('androidAndroid', 'iosiOS')
            assert wait(lambda: runs(), 30, 'the Android member did not run') == [
                '--surface=screen --device=PHONE1'], runs()
            assert (shop / 'android/.ran').exists(), 'the Android member ran elsewhere'
            assert not (shop / 'ui/.ran').exists()
            settle(terminal)
            print('PASS: a workspace root asks which project runs, without its library, and runs it in place',
                  flush=True)
            assert 'plugin style sheet has errors' not in (out / 'tern.log').read_text()
        finally:
            subprocess.run(['pkill', '-f', str(fake_runtime)])
            for process in [server, daemon]:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
