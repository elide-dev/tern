"""Read the keyed `elide build --inspect` listing used by the Build surface."""
import os
import re
import subprocess
from dataclasses import dataclass


@dataclass
class InspectTask:
    key: str
    label: str
    has_options: bool = False


def inspect_tasks(runtime, project):
    result = subprocess.run([runtime, 'build', '--inspect'], cwd=project, capture_output=True, text=True, timeout=120,
                            env={**os.environ, 'ELIDE_INSPECT_TASK_KEYS': '1', 'NO_COLOR': '1', 'LANG': 'en_US.UTF-8'})
    assert result.returncode == 0, result.stderr or result.stdout
    lines = iter(result.stdout.splitlines())
    header = next((m for line in lines if (m := re.fullmatch(r'(\d+) tasks? available:', line))), None)
    assert header, result.stdout
    tasks = []
    for line in lines:
        if line and not line.startswith(' '):
            break
        if row := re.fullmatch(r'  (\S+)(?:  +.*)?', line):
            key = row[1]
            tasks.append(InspectTask(key, key))
        elif line.startswith('    display: '):
            tasks[-1].label = line.removeprefix('    display: ')
        elif line.startswith('    -'):
            tasks[-1].has_options = True
    assert len(tasks) == int(header[1]), result.stdout
    return tasks
