"""An Elide run in an iOS project, in real Tern with the Elide plugin: new shells name a directory
(ELIDE_IOS_SIMULATOR_ANNOUNCE) where Elide announces the simulator it selects for the run and the
pane it runs in; the plugin opens that simulator's pane beside the terminal."""
import argparse
import json
import os
import re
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
out = root / '.dev/scratch/ios-run-test'
out.mkdir(parents=True, exist_ok=True)
runtime = str(Path(args.runtime).resolve())
project = Path(args.project).resolve()
tern = shutil.which('tern')
assert tern, 'tern is not on PATH'


def ps():
    return subprocess.check_output(['ps', '-axo', 'args'], text=True).splitlines()


with tempfile.TemporaryDirectory(prefix='tar-', dir='/tmp') as temporary:
    state = Path(temporary)
    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(root / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    (package / 'bin').mkdir()
    for name in ['elide-tern-ios', 'elide-tern-ios-screen']:
        shutil.copy2(root / 'dist' / name, package / 'bin' / name)
    (package / 'config.json').write_text(json.dumps({'broker': str(root / 'dist/elide-tern-broker'),
                                                      'runtime': runtime}))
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
            marker = 'ios-run-' + str(uuid.uuid4()) + ':'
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
            """Answers the plugin's offer to stop a simulator whose pane closed (its first item,
            `offer`) with `label` instead. Until answered, the offer has the keyboard."""
            def selected():
                return (ctl('state').get('picker') or {}).get('selected')
            wait(lambda: selected() == offer, 60, 'no offer: ' + offer)
            ctl('key', 'ArrowDown')
            wait(lambda: selected() == label, 10, 'the offer has no item: ' + label)
            ctl('key', 'Enter')
            wait(lambda: not ctl('state').get('picker'), 10, 'the offer stayed open')

        udid = None
        booted = []
        try:
            wait(socket.exists)
            wait(lambda: (ctl('state').get('focused') or {}).get('prompt'), what='no shell started')
            # 1. A new shell names the announcement directory.
            announce = state / 'announce'
            ctl('run', 'printenv ELIDE_IOS_SIMULATOR_ANNOUNCE > ' + shlex.quote(str(announce)))
            wait(lambda: announce.exists() and announce.read_text().strip(), what='printenv wrote nothing')
            assert announce.read_text().strip().endswith('/ios/started'), announce.read_text()
            # 2. `elide run` selects a simulator and announces it; the plugin opens its pane.
            terminal = lua('cx.session:focused()')
            # Displays of another Tern running on this machine are not this window's.
            existing = {row for row in ps() if 'elide-tern-ios display' in row}
            def display():
                for row in ps():
                    if 'elide-tern-ios display' in row and '--udid ' in row and row not in existing:
                        parts = row.split()
                        return parts[parts.index('--udid') + 1]
                return None
            udid = run(shlex.join(['cd', str(project)]) + ' && ' + shlex.join([runtime, 'run']),
                       display, 1800, 'no simulator pane opened')
            row = next(row for row in ps() if 'elide-tern-ios display' in row and '--udid ' + udid in row)
            parts = row.split()
            name_at = parts.index('--name') + 1
            # The name runs until the next flag.
            name = ' '.join(next_parts for next_parts in
                            parts[name_at:next((i for i in range(name_at, len(parts))
                                                if parts[i].startswith('--')), len(parts))])
            # 3. The simulator pane took focus and is titled after the simulator.
            device = lua('cx.session:focused()')
            assert device != terminal
            title = name + ' · ' + udid[:8]
            wait(lambda: lua('cx.session:pane(' + str(device) + ').title') == title, 120,
                 'the simulator pane is not titled ' + title)
            time.sleep(5)
            shot = ctl('shot', 'ios-run')
            # 4. Later runs reuse the simulator pane: of two markers claimed at once, the newest's
            # simulator replaces the open one, and no second simulator pane opens.
            others = [d for runtime_devices in json.loads(subprocess.check_output(
                ['xcrun', 'simctl', 'list', '--json', 'devices', 'available'], text=True))['devices'].values()
                for d in runtime_devices if d['udid'] != udid]
            others = sorted(others, key=lambda d: d['state'] != 'Booted')[:2]
            assert len(others) == 2, 'two more simulators are needed'
            for other in others:
                if other['state'] != 'Booted':
                    subprocess.run(['xcrun', 'simctl', 'boot', other['udid']], check=True, timeout=300)
                    booted.append(other['udid'])
            started = Path(announce.read_text().strip())
            for offset, other in enumerate(others):
                marker = started / (other['udid'] + '.json')
                marker.with_suffix('.tmp').write_text(json.dumps(
                    {'udid': other['udid'], 'name': other['name'], 'pane': terminal, 'time': int(time.time()) + offset}))
                marker.with_suffix('.tmp').rename(marker)
            newest = others[1]['name'] + ' · ' + others[1]['udid'][:8]

            def simulator_panes():
                titles = lua('(function() local t = {} for _, i in cx.session:panes() do '
                             'if i.exited == nil then table.insert(t, i.title or "") end end return t end)()')
                return [t for t in titles if re.search(r' · [0-9A-F]{8}( \(failed\))?$', t)]
            wait(lambda: simulator_panes() == [newest], 120,
                 'the newest run did not take the open simulator pane')
            time.sleep(3)
            assert simulator_panes() == [newest], simulator_panes()
            # The run's simulator lost its pane to the newest one and goes on running the app.
            keep('Stop simulator ' + name, 'Keep the simulator running')
            # 5. Ctrl-C in the terminal stops the run.
            lua('cx.layout:focus(' + str(terminal) + ')')
            ctl('key', 'ctrl+c')
            wait(lambda: not any(runtime + ' run' in row for row in ps()), 60, 'the run did not stop')
            print('PASS: announce directory named in new shells, simulator pane opened, titled and reused', flush=True)
            print('Shot:', shot.get('path') or out)
        finally:
            for process in [server, daemon]:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            if udid:
                subprocess.run(['xcrun', 'simctl', 'shutdown', udid], timeout=120)
            for other in booted:
                subprocess.run(['xcrun', 'simctl', 'shutdown', other], timeout=120)
