"""What the plugin tells Tern outside its own panes, in a headless Tern (`tern serve`, the plugin
loaded as a fixture; no window opens): the editor's status on its tab and in the inbox, the guard on
closing unsaved text, and the project widget's card. Usage: python3 tests/status.py --runtime /path/to/elide"""
import argparse, json, os, shutil, subprocess, tempfile, time
from pathlib import Path
from tern_config import config_dir

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--runtime', required=True, help='Elide runtime with `elide build` and the debugger')
runtime = str(Path(parser.parse_args().runtime).resolve())
out = ROOT / '.dev/scratch/status-test'
shutil.rmtree(out, ignore_errors=True)
out.mkdir(parents=True)
results = []

def check(name, ok, detail=''):
    results.append((name, bool(ok)))
    print(('ok   ' if ok else 'FAIL ') + name + ('' if ok else ': ' + str(detail)[:1500]), flush=True)

with tempfile.TemporaryDirectory(prefix='st-', dir='/tmp') as temporary:
    base = Path(temporary).resolve()
    project = base / 'status-example'; project.mkdir()
    (project / 'elide.pkl').write_text('amends "elide:project.pkl"\nname = "status-example"\n')
    main = project / 'main.mjs'
    main.write_text('function compute(input) {\n  const base = input + 1;\n  const result = base * 2;\n'
                    '  console.log("computed", result);\n  return result;\n}\ncompute(20);\n')
    state = base / 'state'
    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(ROOT / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    (package / 'config.json').write_text(json.dumps({'runtime': runtime, 'broker': str(ROOT / 'dist/elide-tern-broker')}))
    (state / 'crates/tern/goldens').mkdir(parents=True)
    env = {**os.environ, 'STENCIL_FIXTURE_ROOT': str(state / 'crates/tern'), 'TERN_PLUGIN_DATA': str(state / 'data'),
           'TERN_DAEMON_SOCKET': str(state / 'daemon.sock'), 'TERN_CONFIG_DIR': config_dir(state / 'config')}
    sock = base / 'c.sock'
    log = (out / 'tern.log').open('w')
    server = subprocess.Popen(['tern', 'serve', '--control', str(sock), '--out', str(out)], stdout=log, stderr=log,
                              env=env, cwd=project)

    # Selectors and scenario words go as they are; text is quoted for the scenario parser.
    BARE = {'tree', 'click', 'key', 'tab', 'widgets', 'plugins', 'shot'}

    def ctl(command, *words):
        r = subprocess.run(['tern', 'ctl', '--control', str(sock), command,
                            *(str(w) if command in BARE else json.dumps(str(w), ensure_ascii=False) for w in words)],
                           capture_output=True, text=True, timeout=30, env=env)
        return json.loads(r.stdout)

    def nodes(selector):
        return ctl('tree', selector).get('nodes') or []

    def texts(selector):
        return [node.get('text') or '' for node in nodes(selector)]

    def tabs():
        return [(tab['title'], tab['busy']) for tab in ctl('state')['tabs']]

    def inbox():
        return [(entry['kind'], entry['detail']) for entry in ctl('state')['inbox']['entries']]

    def wait(predicate, seconds=60):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(.2)
        return None

    def helpers():
        found = subprocess.run(['pgrep', '-f', 'elide-tern-broker watch ' + str(state)], capture_output=True, text=True)
        return len(found.stdout.split())

    try:
        wait(lambda: sock.exists(), 20)
        ctl('ready')
        ctl('plugins', 'fixtures')

        # The project widget: the project's name, then how the last `elide` command ended.
        ctl('widgets', 'set', 'cwd', 'spacer', 'elide/project')
        chip = wait(lambda: [text for text in texts('#widgetbar .wg') if text == 'status-example'], 20)
        check('the widget names the focused pane\'s project', chip, texts('#widgetbar .wg'))
        ctl('widgets', 'card', 'elide/project')
        rows = wait(lambda: texts('.wgc-plugin-row'), 10) or []
        check('its card offers the project and what to start', rows == ['Projectstatus-exampleWorkspaceActions…', 'StartBuildTestRun'], rows)
        ctl('widgets', 'card')
        ctl('type', 'elide build no-such-task')
        ctl('key', 'Enter')
        ctl('widgets', 'card', 'elide/project')
        failed = wait(lambda: [row for row in texts('.wgc-plugin-row') if row.startswith('LastBuild failed')], 120)
        check('the card shows how the last build ended, with Rebuild', failed and failed[0].endswith('Rebuild'), texts('.wgc-plugin-row'))
        before = len(tabs())
        ctl('click', '.wgc-plugin-row:nth-of-type(1) .wgc-plugin-act:nth-of-type(1)')
        check('Workspace opens the project workspace', wait(lambda: len(tabs()) > before, 20), tabs())
        ctl('widgets', 'card')

        # The editor: unsaved text shows as working, and Tern does not close the pane on ⌘W.
        ctl('tab', 'new')
        ctl('open-url', f'elide://source?root={project}&path={main}&line=3&overlay=debug')
        check('the editor opens', wait(lambda: nodes('[data-role~="source-editor"]'), 30))
        count = len(tabs())
        ctl('type', 'z')
        check('unsaved text reports working', wait(lambda: ('main.mjs ●', True) in tabs(), 10), tabs())
        ctl('key', 'Meta+w')
        time.sleep(1)
        check('Tern asks before closing unsaved text', len(tabs()) == count and ('main.mjs ●', True) in tabs(), tabs())
        ctl('key', 'Escape')
        ctl('key', 'Backspace')
        ctl('key', 'Meta+s')
        check('a saved editor reports nothing', wait(lambda: ('main.mjs', False) in tabs(), 10), tabs())
        check('the file is as it was', main.read_text().startswith('function compute(input) {\n  const base'), main.read_text())

        # The debugger: one watch follows it; a pause is news in the inbox of a tab out of view.
        check('one broker watch follows the debugger', wait(lambda: helpers() == 1, 20), helpers())
        ctl('key', 'F9')
        ctl('key', 'F5')
        ctl('tab', 'new')
        paused = wait(lambda: [entry for entry in inbox() if entry == ('waiting', 'Paused at main.mjs:3')], 90)
        check('a pause out of view is listed as waiting', paused, inbox())
        ctl('tab', 'prev')
        wait(lambda: not inbox(), 10)
        ctl('key', 'F5')
        ctl('tab', 'next')
        ended = wait(lambda: [entry for entry in inbox() if entry == ('finished', 'Debugging main.mjs ended')], 60)
        check('the end of the target is listed as finished', ended, inbox())
        ctl('tab', 'prev')
        ctl('key', 'Escape')
        check('leaving the Debug overlay ends the watch', wait(lambda: helpers() == 0, 20), helpers())
    finally:
        try:
            ctl('quit')
            server.wait(10)
        except Exception:
            server.kill()
        log.close()
    check('no watch outlives Tern', wait(lambda: helpers() == 0, 10), helpers())

failed = [name for name, ok in results if not ok]
print(f'{len(results) - len(failed)} of {len(results)} checks passed')
raise SystemExit(1 if failed else 0)
