"""Exercise the native Project page (`elide project info`) in real Tern: a workspace root's
members in plain text and JSON, the full page with a member's page and the task list opened in
place and left with q, and the inline block with link buttons."""
import argparse
import json
import os
import shlex
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--runtime', required=True)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
out = root / '.dev/scratch/project-info-test'
out.mkdir(parents=True, exist_ok=True)
runtime = str(Path(args.runtime).resolve())
host = root / 'dist/elide-tern-project-info'
tern = shutil.which('tern')

with tempfile.TemporaryDirectory(prefix='project-info-') as temporary:
    state = Path(temporary)
    project = (state / 'Shop λ').resolve()
    app = project / 'app'
    core = project / 'libs/core'
    (app / 'src/main/com/example').mkdir(parents=True)
    core.mkdir(parents=True)
    (project / 'elide.pkl').write_text(
        'amends "elide:project.pkl"\n\nname = "shop"\nversion = "1.2.0"\n\n'
        'workspace {\n  members {\n    "app"\n    "libs/core"\n  }\n}\n\n'
        'scripts {\n  ["hello"] = "echo hello"\n}\n')
    (app / 'elide.pkl').write_text('amends "elide:project.pkl"\n\nname = "app"\n\njvm {\n    main = "com.example.HelloKt"\n}\n')
    (app / 'src/main/com/example/Hello.kt').write_text('package com.example\n\nfun main() = println(greeting())\n\nfun greeting(): String = "Hello Elide!"\n')
    (core / 'elide.pkl').write_text('amends "elide:project.pkl"\n\nname = "core"\ndescription = "Shared code"\n')
    plain_env = {**os.environ, 'NO_COLOR': '1', 'LANG': 'en_US.UTF-8'}

    def engine(*extra, cwd=project):
        result = subprocess.run([runtime, 'project', 'info', *extra], cwd=cwd, capture_output=True, text=True,
                                timeout=120, env=plain_env)
        assert result.returncode == 0, result.stderr[-2000:]
        return result.stdout

    # Plain: the members in text and in the JSON document.
    text = engine()
    lines = text.splitlines()
    assert 'Members' in text, text
    assert any('app' in line and 'shop' not in line.lower() for line in lines), text
    assert any('core' in line and 'libs/core' in line for line in lines), text
    report = json.loads(engine('--format=json'))
    assert [m['name'] for m in report['members']] == ['app', 'core'], report
    assert Path(report['members'][1]['root']).resolve() == core.resolve(), report
    assert 'workspace' not in report, report
    member = json.loads(engine('--format=json', cwd=app))
    assert Path(member['workspace']['root']).resolve() == project, member
    assert 'members' not in member, member

    socket = state / 'control.sock'
    with (out / 'tern.log').open('w') as log:
        server = subprocess.Popen([tern, 'serve', '--control', str(socket), '--out', str(out)], stdout=log, stderr=log)

        def ctl(command, *values):
            result = subprocess.run([tern, 'ctl', '--control', str(socket), command,
                *(str(v) if command == 'tree' else json.dumps(str(v), ensure_ascii=False) for v in values)],
                capture_output=True, text=True, timeout=30)
            reply = json.loads(result.stdout)
            assert reply.get('ok'), reply
            return reply

        def tree(selector='.sf-main'):
            return json.dumps(ctl('tree', selector), ensure_ascii=False)

        def nodes(selector):
            return ctl('tree', selector).get('nodes') or []

        def wait(predicate, timeout=180, step=.2):
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if predicate(): return
                time.sleep(step)
            raise AssertionError(tree())

        def host_running():
            rows = subprocess.check_output(['ps', '-axo', 'command'], text=True)
            return any(str(host) in row for row in rows.splitlines())

        def run(*extra):
            ctl('run', 'cd ' + shlex.quote(str(project)) + ' && ' + shlex.join([str(host), runtime, *extra]))

        def heading():
            return tree('[data-role="info-heading"]')

        try:
            wait(socket.exists)
            # The full page of the workspace root.
            run('--surface=screen')
            wait(lambda: len(nodes('[data-role="info-member"]')) == 2)
            assert 'shop' in heading() and 'v1.2.0' in heading(), heading()
            assert str(project) in tree('[data-role="info-location"]'), tree('[data-role="info-location"]')
            assert 'hello' in tree('[data-role="info-section"]'), tree()
            keys = tree('[data-role="info-keys"]')
            assert 'build tasks' in keys and 'quit' in keys, keys
            assert 'elide://' not in tree('[data-role="info-members"] *'), 'the page opens members in place, it links none'
            ctl('appearance', 'light')
            ctl('shot', 'info-screen-light')
            ctl('appearance', 'dark')
            ctl('shot', 'info-screen-dark')
            ctl('appearance', 'light')
            # A member's page, in place, with a way back.
            ctl('click', '[data-role="info-member-open"]')
            wait(lambda: nodes('[data-role="info-back"]') and 'app' in heading()
                 and nodes('[data-role="info-location"]'))
            assert str(project) in tree('[data-role="info-location"]'), tree('[data-role="info-location"]')
            assert not nodes('[data-role="info-member"]'), 'a member lists no members'
            # Its task list, in place; q returns to the member, then to the workspace. A workspace's
            # list opens folded to its projects, so the project groups are what shows.
            ctl('click', '[data-role="info-tasks"]')
            wait(lambda: nodes('[data-role="inspect-project"]') and len(nodes('[data-role="inspect-back"]')) == 1)
            assert 'project' in tree('[data-role="inspect-keys"]'), tree('[data-role="inspect-keys"]')
            ctl('key', 'q')
            wait(lambda: nodes('[data-role="info-back"]') and not nodes('[data-role="inspect-project"]'))
            ctl('key', 'q')
            wait(lambda: len(nodes('[data-role="info-member"]')) == 2 and not nodes('[data-role="info-back"]'))
            # b opens the workspace's own task list.
            ctl('key', 'b')
            wait(lambda: nodes('[data-role="inspect-project"]'))
            ctl('key', 'q')
            wait(lambda: len(nodes('[data-role="info-member"]')) == 2 and not nodes('[data-role="inspect-project"]'))
            ctl('key', 'q')
            wait(lambda: not host_running())
            # Bare, the page draws inline and stays in scrollback; its buttons link the pages.
            run()
            wait(lambda: len(nodes('[data-role="info-member"]')) == 2)
            wait(lambda: not host_running())
            assert nodes('.sf-main'), 'the inline block left scrollback'
            assert not nodes('.sf-dock'), 'inline has no dock'
            assert not nodes('[data-role="info-keys"]'), 'inline has no key legend'
            buttons = nodes('[data-role="info-member-open"]')
            assert [b.get('title') for b in buttons] == ['Project info for app', 'Project info for core'], buttons
            assert len(nodes('[data-role="info-tasks"]')) == 1, tree('[data-role="info-heading"] *')
            ctl('appearance', 'light')
            ctl('shot', 'info-inline-light')
            ctl('appearance', 'dark')
            ctl('shot', 'info-inline-dark')
            ctl('appearance', 'light')
            print('PASS: members in text and JSON, full page with member page and task list in place and back, inline block with link buttons')
            print('Shots:', *(str(out / 'serve' / f'{name}.png') for name in ['info-screen-light', 'info-screen-dark', 'info-inline-light', 'info-inline-dark']))
        finally:
            server.terminate()
            try: server.wait(timeout=10)
            except subprocess.TimeoutExpired: server.kill(); server.wait()
