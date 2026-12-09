"""Window integration points in an isolated desktop window: the build and tap lenses, elide:// links,
project chrome and command_finished. Usage: python3 tests/integration.py --runtime /path/to/elide"""
import argparse, json, os, re, shlex, shutil, subprocess, sys, tempfile, time, uuid
from pathlib import Path
from tern_config import config_dir, daemon_command

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--runtime', required=True, help='Elide runtime with `elide build` and `elide test --reporter=tap`')
runtime = str(Path(parser.parse_args().runtime).resolve())
saved = ROOT / '.dev/scratch/integration-test'
results = []

def check(name, ok, detail=''):
    results.append((name, bool(ok)))
    print(('ok   ' if ok else 'FAIL ') + name + ('' if ok else ': ' + str(detail)[:1500]), flush=True)

with tempfile.TemporaryDirectory(prefix='w3-', dir='/tmp') as temporary:
    base = Path(temporary).resolve()
    build = base / 'buildp'; (build / 'src/main/java').mkdir(parents=True)
    (build / 'elide.pkl').write_text('amends "elide:project.pkl"\n\nname = "build-smoke"\n\njvm {\n  main = "Hello"\n}\n')
    (build / 'src/main/java/Hello.java').write_text(
        'public class Hello {\n  public static void main(String[] args) {\n    int x = "oops";\n'
        '    System.out.println(x)\n  }\n}\n')
    tapp = base / 'tapp'; tapp.mkdir()
    (tapp / 'elide.pkl').write_text('amends "elide:project.pkl"\nname = "tap-smoke"\n')
    (tapp / 'sample.test.mjs').write_text(
        'import { test } from "node:test";\nimport assert from "node:assert";\n'
        'test("adds", () => { assert.strictEqual(1 + 1, 2); });\n'
        'test("fails", () => { assert.strictEqual(1 + 1, 3); });\n')
    (tapp / 'two.js').write_text('one\ntwo\nthree\n')
    (tapp / 'notes.md').write_text('# Notes\n')
    (tapp / 'wait.mjs').write_text('setTimeout(() => {}, 60000);\n')
    (tapp / 'nested').mkdir()
    outside = base / 'outside.txt'; outside.write_text('outside\n')
    unvisited = base / 'unvisited'; unvisited.mkdir()
    (unvisited / 'elide.pkl').write_text('amends "elide:project.pkl"\nname = "unvisited"\n')
    wsp = base / 'wsp'; (wsp / 'app').mkdir(parents=True); (wsp / 'nomanifest').mkdir()
    (wsp / 'elide.pkl').write_text('amends "elide:project.pkl"\n\nname = "ws-smoke"\n\nworkspace {\n  members {\n    "app"\n  }\n}\n')
    (wsp / 'app/elide.pkl').write_text('amends "elide:project.pkl"\n\nname = "ws-app"\n')
    state = base / 'state'; (state / 'config').mkdir(parents=True)
    package = state / 'crates/plugins/fixtures/elide'
    shutil.copytree(ROOT / 'plugin', package, ignore=shutil.ignore_patterns('config.json', 'tern.d.luau'))
    (package / 'config.json').write_text(json.dumps({'runtime': runtime, 'broker': str(ROOT / 'dist/elide-tern-broker')}))
    (state / 'crates/tern/goldens').mkdir(parents=True)
    env = {**os.environ, 'STENCIL_FIXTURE_ROOT': str(state / 'crates/tern'), 'TERN_PLUGIN_DATA': str(state / 'data'),
           'TERN_DAEMON_SOCKET': str(state / 'daemon.sock'), 'TERN_CONFIG_DIR': config_dir(state / 'config')}
    out = base / 'out'; out.mkdir(); log = (out / 'tern.log').open('w')
    subprocess.run(['tern', 'plugin', 'link', str(package)], env=env, check=True, stdout=log, stderr=log)
    daemon = subprocess.Popen(daemon_command(state / 'daemon.sock'), stdout=log, stderr=log, env=env)
    sock = base / 'c.sock'
    server = subprocess.Popen(['tern', '--control', str(sock), '--out', str(out), '--dir', str(tapp / 'nested')],
                              stdout=log, stderr=log, env=env)

    def ctl(command, *words):
        r = subprocess.run(['tern', 'ctl', '--control', str(sock), command,
                            *(str(w) if command == 'tree' else json.dumps(str(w), ensure_ascii=False) for w in words)],
                           capture_output=True, text=True, timeout=30)
        return json.loads(r.stdout)

    def tree(selector):
        return json.dumps(ctl('tree', selector), ensure_ascii=False)

    def wait(predicate, seconds=60):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(.25)
        return None

    def lua(code):
        marker = 'w3-' + str(uuid.uuid4()) + ':'
        ctl('carly', 'lua', code + '\nprint(' + json.dumps(marker) + ')')
        def done():
            value = ctl('state').get('carly', {}).get('last_tool')
            return value if value and (marker in value.get('text', '') or value.get('error')) else None
        value = wait(done, 30)
        ctl('carly', 'close')
        return value

    def lua_value(expression):
        marker = 'w3-' + str(uuid.uuid4()) + ':'
        result = lua('print(' + json.dumps(marker) + ' .. tern.json.encode(' + expression + '))')
        text = (result or {}).get('text', '')
        line = next((line for line in text.splitlines() if marker in line), None)
        return json.loads(line.split(marker, 1)[1]) if line else None

    # Types a line and Enter. Not `ctl run`, which waits for the pane's output to settle: a live
    # inline surface (the Build or Tests page in flow mode) can keep it from settling past ctl's
    # 30 s. The shell runs typed lines in order, and every check waits for its own result.
    def run(line):
        ctl('type', line)
        ctl('key', 'Enter')
        time.sleep(.3)

    try:
        wait(sock.exists)
        time.sleep(4)
        ctl('widgets', 'classic')
        plugins = subprocess.run(['tern', 'plugin', 'list', '--json'], env=env, capture_output=True, text=True).stdout
        check('plugin loads', 'elide' in plugins, plugins)
        bindir = str(Path(runtime).parent)
        run('export PATH=' + shlex.quote(bindir) + ':$PATH')

        # Chrome: from tapp/nested the default title would be "nested"; the project names it "tapp".
        check('status segment', wait(lambda: 'tapp' in tree('.wg-status-chip')), tree('.wg-status-chip'))
        ctl('plugins', 'run', 'plugin.elide.project')
        menu = wait(lambda: (lambda t: t if 'Run tests' in t else None)(tree('#pick')), 30) or tree('#pick')
        check('menu hides test runs before any run', 'Run tests' in menu and 'View test runs' not in menu, menu)
        check('menu offers project info', 'Project info' in menu, menu)
        ctl('key', 'Escape')
        # `ctl state` reports Tern's own title; the drawn tab carries the formatter's.
        check('tab title from project', wait(lambda: any((n.get('title') or '').startswith('tapp ') for n in ctl('tree', '[role=tab]').get('nodes', [])), 20),
              tree('[role=tab]'))
        check('no plugin error toast', 'failed' not in tree('.toast'), tree('.toast'))
        run('cd ' + shlex.quote(str(tapp)))

        def last_block():
            nodes = ctl('tree', '.sf-block').get('nodes', [])
            return nodes[-1] if nodes else None
        def block_text(count):
            nodes = ctl('tree', '.sf-block').get('nodes', [])
            return json.dumps(nodes[count:], ensure_ascii=False) if len(nodes) > count else ''

        # TAP lens and the failing-test toast from command_finished.
        before = len(ctl('tree', '.sf-block').get('nodes', []))
        run('elide test --reporter=tap sample.test.mjs')
        check('tests failed toast', wait(lambda: 'Tests failed' in tree('.toast'), 240), tree('.toast'))
        tap = wait(lambda: (lambda t: t if 'not ok' in t else None)(block_text(before)), 30) or block_text(before)
        check('tap lens summary', '1 passed' in tap and '1 failed' in tap, tap)
        check('tap lens rows', 'adds' in tap and 'fails' in tap and 'strictly equal' in tap, tap)
        check('outcome segment', wait(lambda: 'Tests failed' in tree('.wg-status-chip'), 10), tree('.wg-status-chip'))
        # The lens also takes `--reporter tap` and a global option before `test` (M21).
        before = len(ctl('tree', '.sf-block').get('nodes', []))
        run('elide --no-color test --reporter tap sample.test.mjs')
        tap = wait(lambda: (lambda t: t if '1 passed' in t else None)(block_text(before)), 240) or block_text(before)
        check('tap lens after a global option, space form', '1 passed' in tap and '1 failed' in tap, tap)

        # An interrupted run (status 128 and up) is neither a pass nor a failure.
        run('elide run wait.mjs')
        time.sleep(4)
        ctl('key', 'Control+c')
        check('interrupted segment', wait(lambda: 'Run interrupted' in tree('.wg-status-chip'), 20), tree('.wg-status-chip'))

        # Build lens on a Java compile error.
        before = len(ctl('tree', '.sf-block').get('nodes', []))
        run('cd ' + shlex.quote(str(build)))
        run('elide build')
        check('build segment', wait(lambda: 'Build failed' in tree('.wg-status-chip'), 280), tree('.wg-status-chip'))
        # Runtimes with the native Build surface draw it inline under Tern; older ones print plain
        # output, which the build lens reads. Either way the error, its location and excerpt show.
        def build_view():
            text = block_text(before) + tree('.sf-main *')
            return text if 'expected' in text else None
        built = wait(build_view, 30) or ''
        check('build diagnostic shown', 'expected' in built and 'Hello.java' in built and ':4:26' in built, built)
        check('build excerpt shown', 'System.out.println' in built, built)
        ctl('shot', 'lenses')
        run('cd ' + shlex.quote(str(tapp)))
        wait(lambda: 'tapp' in tree('.wg-status-chip'), 30)
        check('outcome stays with its project', 'Build failed' not in tree('.wg-status-chip'), tree('.wg-status-chip'))

        # Issue #3: past a pipe the shell's status is `cat`'s. Failing tests piped through `cat`
        # end with status 0, and no report says otherwise: none is claimed.
        piped = 'elide test --reporter=tap sample.test.mjs | cat'
        run(piped)
        finished = wait(lambda: piped in json.dumps((ctl('state').get('focused') or {}).get('last')), 240)
        check('piped command claims no outcome', finished and 'Tests' not in tree('.wg-status-chip'),
              tree('.wg-status-chip'))

        # elide:// links as the system hands them to Tern (tern.route.link).
        def opened(path):
            return wait(lambda: any(Path(b['path']).resolve() == path.resolve() for b in ctl('state').get('file_blocks', [])), 15)
        def toast_after(url, text):
            ctl('open-url', url)
            return wait(lambda: text in tree('.toast'), 10)
        # Sources inside a known project open the Elide source block; other files open Tern's editor.
        def source_block(text):
            return wait(lambda: text in tree('[data-role~="source-editor"]'), 15)
        ctl('open-url', 'elide://source?path=' + str(tapp / 'two.js') + '&line=2')
        check('source link opens', source_block('three'), tree('[data-role~="source-editor"]'))
        ctl('open-url', 'elide://source?root=' + str(tapp) + '&path=' + str(tapp / 'sample.test.mjs') + '&line=3')
        check('source link with root opens', source_block('strictEqual'), tree('[data-role~="source-editor"]'))
        # Pkl opens in the source block too (since d80f9c4); Markdown is not a source.
        ctl('open-url', 'elide://source?root=' + str(tapp) + '&path=' + str(tapp / 'notes.md'))
        check('non-source link opens the editor', opened(tapp / 'notes.md'), ctl('state').get('file_blocks'))
        def none_open(path):
            return not any(Path(b['path']).resolve() == path.resolve() for b in ctl('state').get('file_blocks', []))
        check('outside root rejected', toast_after('elide://source?root=' + str(tapp) + '&path=' + str(outside), 'malformed') and none_open(outside), tree('.toast'))
        check('undetected project rejected', toast_after('elide://source?path=' + str(outside), 'outside a detected project') and none_open(outside), tree('.toast'))
        check('dotdot rejected', toast_after('elide://source?path=' + str(tapp) + '/../outside.txt', 'malformed') and none_open(outside), tree('.toast'))
        check('root without manifest rejected', toast_after('elide://tests?root=' + str(base), 'no elide.pkl'), tree('.toast'))
        check('other scheme untouched', ctl('open-url', 'elide-not://x').get('ok'))
        tabs = len(ctl('state')['tabs'])
        ctl('open-url', 'elide://tests?root=' + str(tapp))
        check('tests link opens project tests', wait(lambda: len(ctl('state')['tabs']) > tabs, 60), ctl('state')['tabs'])

        # A root this window never detected is not trusted from a link: a picker names it first.
        tabs = len(ctl('state')['tabs'])
        ctl('open-url', 'elide://tests?root=' + str(unvisited))
        check('unknown root asks first', wait(lambda: 'unvisited' in tree('#pick'), 10), tree('#pick'))
        ctl('key', 'Escape')
        time.sleep(3)
        check('cancel launches nothing', len(ctl('state')['tabs']) == tabs and 'unvisited' not in tree('#pick'),
              ctl('state')['tabs'])
        ctl('open-url', 'elide://debug?root=' + str(unvisited) + '&path=' + str(unvisited / 'elide.pkl'))
        check('debug link asks first too', wait(lambda: 'unvisited' in tree('#pick'), 10), tree('#pick'))
        ctl('key', 'Escape')
        ctl('open-url', 'elide://tests?root=' + str(unvisited))
        wait(lambda: 'unvisited' in tree('#pick'), 10)
        ctl('key', 'Enter')
        check('confirmed root opens', wait(lambda: len(ctl('state')['tabs']) > tabs, 60), ctl('state')['tabs'])
        # elide://help runs `elide help <url>` in a new pane beside the link's pane, else in a new tab.
        check('bad help topic rejected', toast_after('elide://help?topic=Bad%20Topic', 'malformed'), tree('.toast'))
        before = {pane['pane'] for pane in lua_value('cx.session:panes()') or []}
        ctl('open-url', 'elide://help?topic=getting-started')
        def new_pane():
            return next((pane for pane in lua_value('cx.session:panes()') or [] if pane['pane'] not in before), None)
        pane = wait(new_pane, 30)
        check('help link opens a pane', pane, lua_value('cx.session:panes()'))
        # Pane info carries no command line; the pane execs the runtime, so its process shows it.
        def help_process():
            listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
            return next((line for line in listing.splitlines()
                         if line.startswith(runtime + ' --ignore-version help elide://help?topic=getting-started')), None)
        check('help pane runs elide help', pane and wait(help_process, 30), pane)
        # elide://build opens the task's Build page beside the link's pane; an option as target is refused.
        listing = subprocess.run([runtime, 'build', '--inspect'], cwd=build, capture_output=True, text=True, timeout=120,
                                 env={**os.environ, 'NO_COLOR': '1', 'LANG': 'en_US.UTF-8'}).stdout
        names, listed = [], False
        for line in listing.splitlines():
            if re.match(r'^\d+ tasks? available:$', line):
                listed = True
            elif listed and line and not line.startswith(' '):
                break
            elif listed and (found := re.match(r'^  (\S+)', line)):
                names.append(found.group(1))
        check('build fixture lists tasks', names, listing)
        check('option as build target rejected', toast_after('elide://build?root=' + str(build) + '&target=-x', 'malformed'), tree('.toast'))
        if names:
            ctl('open-url', 'elide://build?root=' + str(build) + '&target=' + names[0])
            # A root this window has not detected asks first, as for tests and debug.
            if wait(lambda: 'buildp' in tree('#pick'), 10):
                ctl('key', 'Enter')
            def build_process():
                listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
                return next((line for line in listing.splitlines()
                             if line.startswith(runtime + ' --ignore-version build') and line.endswith(' ' + names[0])), None)
            check("build link opens the task's page", wait(build_process, 30), names[0])
            # The inline task list's play button: a click hands its elide://build link to the
            # plugin's route, which opens the task's page. Needs the dev host (`make building`).
            host = ROOT / 'dist/elide-tern-build'
            if host.exists():
                def build_processes():
                    listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
                    return sum(line.startswith(runtime + ' --ignore-version build') and line.endswith(' ' + names[0])
                               for line in listing.splitlines())
                before = build_processes()
                command = shlex.join(['/bin/sh', '-c', shlex.join([str(host), runtime, '--inspect']) + '; sleep 600'])
                lua('cx.layout:new_tab({ cwd = ' + json.dumps(str(build)) + ', command = ' + json.dumps('exec ' + command) + ' })')
                listed = wait(lambda: ctl('tree', '[data-role="inspect-run"]').get('nodes'), 120)
                check('inline task list shows play buttons', listed, tree('.sf-main'))
                ctl('click', '[data-role="inspect-run"]')
                if wait(lambda: 'buildp' in tree('#pick'), 10):
                    ctl('key', 'Enter')
                check('inline play button opens the task\'s page', wait(lambda: build_processes() > before, 30), before)
        # elide://toolchain opens the project's Toolchains page beside the link's pane; an option as tool is refused.
        check('option as toolchain tool rejected', toast_after('elide://toolchain?root=' + str(build) + '&tool=-x', 'malformed'), tree('.toast'))
        ctl('open-url', 'elide://toolchain?root=' + str(build))
        if wait(lambda: 'buildp' in tree('#pick'), 10):
            ctl('key', 'Enter')
        def toolchain_process():
            listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
            return next((line for line in listing.splitlines()
                         if line.startswith(runtime + ' --ignore-version toolchain')), None)
        check('toolchain link opens the page', wait(toolchain_process, 30), tree('.toast'))
        # In a workspace, `elide project info` in a pane draws the runtime's native Project block; a
        # member's button opens that member's page and elide://tasks the task list, beside the link's
        # pane. Its own tab: the focused pane may be a page that takes the keys typed into it.
        command = shlex.join(['/bin/sh', '-c', shlex.join([runtime, 'project', 'info']) + '; sleep 600'])
        lua('cx.layout:new_tab({ cwd = ' + json.dumps(str(wsp)) + ', command = ' + json.dumps('exec ' + command) + ' })')
        check('project info draws the native block', wait(lambda: 'ws-smoke' in tree('[data-role="info-heading"]'), 120),
              tree('.sf-main'))
        check('the block lists the member', 'ws-app' in tree('[data-role="info-member"]'), tree('[data-role="info-members"]'))
        ctl('click', '[data-role="info-member-open"]')
        if wait(lambda: 'wsp' in tree('#pick'), 10):
            ctl('key', 'Enter')
        def project_process():
            listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
            return next((line for line in listing.splitlines()
                         if line.startswith(runtime + ' --ignore-version project info')), None)
        check("member button opens the member's page",
              wait(project_process, 60) and wait(lambda: 'ws-app' in tree('[data-role="info-heading"]'), 60),
              tree('[data-role="info-heading"]'))
        ctl('open-url', 'elide://tasks?root=' + str(wsp))
        if wait(lambda: 'wsp' in tree('#pick'), 10):
            ctl('key', 'Enter')
        def tasks_process():
            listing = subprocess.run(['ps', '-axo', 'args'], capture_output=True, text=True).stdout
            return next((line for line in listing.splitlines()
                         if line.startswith(runtime + ' --ignore-version build') and line.endswith(' --inspect')), None)
        check('tasks link opens the task list', wait(tasks_process, 30), tree('.toast'))
        check('member outside the root rejected',
              toast_after('elide://project?root=' + str(wsp) + '&path=' + str(base / 'unvisited'), 'malformed'), tree('.toast'))
        check('member without manifest rejected',
              toast_after('elide://project?root=' + str(wsp) + '&path=' + str(wsp / 'nomanifest'), 'no elide.pkl'), tree('.toast'))
        ctl('shot', 'routes')
    finally:
        ctl('quit')
        try:
            server.wait(timeout=10)
        except Exception:
            server.kill()
        daemon.terminate()
        shutil.copytree(out, saved, dirs_exist_ok=True)

failed = [n for n, ok in results if not ok]
print(('FAIL: ' + ', '.join(failed)) if failed else 'PASS: lenses, elide:// routes, chrome and command_finished')
sys.exit(1 if failed else 0)
