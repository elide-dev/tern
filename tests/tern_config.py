"""An isolated Tern config directory (`TERN_CONFIG_DIR`) and session daemon for the desktop harnesses."""
import json
import shutil
from pathlib import Path


def config_dir(path):
    """Creates `path` as a Tern config directory and returns it as a string. A fresh one makes every
    new desktop window open native modals, which block the harness until a person answers them: one
    offering to manage omp and, since Tern 0.9.23, one offering macOS permissions. The recorded
    answers keep them closed."""
    path = Path(path)
    (path / 'omp').mkdir(parents=True, exist_ok=True)
    (path / 'omp/state.json').write_text(json.dumps({'managed': False, 'checked': 0, 'no_build': False, 'offered': True}))
    (path / 'permissions-offered').touch()
    return str(path)


def run_ended(state, before):
    """Why what a run test waits for can no longer happen, from `tern ctl state`: the command in the
    focused terminal ended, or the focused device pane did. `before` is the terminal's `last` when
    the command was typed. None while both go on."""
    focused = state.get('focused') or {}
    if focused.get('exited') is not None:
        return 'the pane exited with status ' + str(focused['exited'])
    last = focused.get('last')
    if last and last != before and not focused.get('running'):
        return last['line'] + ' ended with status ' + str(last['status'])
    return None


def daemon_command(socket):
    """The command starting a session daemon on `socket` as a window starts one: from Tern's own
    executable (the Tern Daemon helper app is gone since Tern 0.9.23). A window whose daemon runs
    another copy of Tern shows a "Restart the session daemon" banner over its top right corner, and
    the banner takes the clicks meant for the controls under it."""
    return [str(Path(shutil.which('tern')).resolve()), 'daemon', '--socket', str(socket)]
