#!/usr/bin/env python3
"""Packs the Elide plugin for a GitHub release: elide-tern-macos-arm64.tar.gz (the Tern plugin
package `elide/`, with the native helpers in `bin/`), a SHA256SUMS that lists it, and the
install.sh that installs that release.

  scripts/package-plugin.py --out DIR --tag TAG [--nightly] [--dist DIR]

`--tag` is the release the installer downloads from; `--nightly` versions the package
`<plugin.toml version>+nightly.<commit date>.<commit>`. Build the helpers first (`make build`).
The archive is reproducible: sorted entries, owner 0, mtime SOURCE_DATE_EPOCH (else 0).
"""
import argparse
from datetime import datetime, timezone
import gzip
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile

SOURCE = Path(__file__).resolve().parents[1]
PLATFORM = 'macos-arm64'
HELPERS = ['broker', 'worker', 'android', 'ios', 'ios-screen']
# No version in the name, so `releases/latest/download/…` and `releases/download/nightly/…` stay put.
ARCHIVE = f'elide-tern-{PLATFORM}.tar.gz'
VERSION = re.compile(r'^version = "([^"\n]+)"$', re.MULTILINE)
# Not packed: a checkout's own settings and its generated type definitions.
LOCAL = {'config.json', 'tern.d.luau'}


def version():
    match = VERSION.search((SOURCE / 'plugin/plugin.toml').read_text())
    if not match:
        raise SystemExit('plugin/plugin.toml has no version')
    return match[1]


def git(*arguments):
    return subprocess.run(['git', *arguments], cwd=SOURCE, check=True, capture_output=True,
                          text=True).stdout.strip()


def nightly_version():
    date = datetime.fromtimestamp(int(git('show', '-s', '--format=%ct', 'HEAD')), timezone.utc)
    return f'{version()}+nightly.{date:%Y%m%d}.{git("rev-parse", "--short=12", "HEAD")}'


def require(condition, message):
    if not condition:
        raise SystemExit(f'Incomplete release: {message}')


def plugin_files(stage, version):
    """The plugin as the repository has it, less local files and dotfiles, at `version`."""
    root = SOURCE / 'plugin'
    for path in sorted(root.rglob('*')):
        relative = path.relative_to(root)
        if relative.as_posix() in LOCAL or any(part.startswith('.') for part in relative.parts):
            continue
        if path.is_symlink():
            raise SystemExit(f'Plugin symlink: {path}')
        if path.is_file():
            target = stage / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, target)
    manifest = stage / 'plugin.toml'
    manifest.write_text(VERSION.sub(f'version = "{version}"', manifest.read_text(), count=1))


def package(out, tag, version, dist=SOURCE / 'dist'):
    if not re.fullmatch(r'[A-Za-z0-9._-]+', tag):
        raise SystemExit(f'Not a release tag: {tag!r}')
    stage = out / 'elide'
    archive = out / ARCHIVE
    if stage.exists() or archive.exists():
        raise SystemExit(f'{stage} or {archive} exists')
    for helper in HELPERS:
        path = dist / f'elide-tern-{helper}'
        require(path.is_file() and os.access(path, os.X_OK), f'{path} is missing; run make build')
    installer = (SOURCE / 'scripts/install.sh').read_text()
    if installer.count('@TAG@') != 1:
        raise SystemExit('scripts/install.sh must name @TAG@ once')
    stage.mkdir(parents=True)
    plugin_files(stage, version)
    (stage / 'bin').mkdir()
    for helper in HELPERS:
        name = f'elide-tern-{helper}'
        shutil.copyfile(dist / name, stage / 'bin' / name)
        (stage / 'bin' / name).chmod(0o755)
        if (dist / f'{name}.LICENSE').is_file():
            shutil.copyfile(dist / f'{name}.LICENSE', stage / 'bin' / f'{name}.LICENSE')
            (stage / 'bin' / f'{name}.LICENSE').chmod(0o644)
    shutil.copyfile(SOURCE / 'LICENSE', stage / 'LICENSE')
    mtime = int(os.environ.get('SOURCE_DATE_EPOCH', '0'))

    def normalized(info):
        info.uid = info.gid = 0
        info.uname = info.gname = ''
        info.mtime = mtime
        # Modes as the content needs them, not as this machine's umask left them.
        info.mode = 0o755 if info.isdir() or info.mode & 0o100 else 0o644
        return info

    # The gzip header carries a time too.
    with archive.open('wb') as raw, \
            gzip.GzipFile(fileobj=raw, mode='wb', filename='', mtime=mtime) as zipped, \
            tarfile.open(fileobj=zipped, mode='w', format=tarfile.PAX_FORMAT) as tar:
        tar.add(stage, arcname='elide', recursive=False, filter=normalized)
        for path in sorted(stage.rglob('*')):
            tar.add(path, arcname=f'elide/{path.relative_to(stage).as_posix()}', recursive=False,
                    filter=normalized)
    shutil.rmtree(stage)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (out / 'SHA256SUMS').write_text(f'{digest}  {ARCHIVE}\n')
    (out / 'install.sh').write_text(installer.replace('@TAG@', tag))
    (out / 'install.sh').chmod(0o755)
    return archive


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--tag', required=True)
    parser.add_argument('--nightly', action='store_true')
    parser.add_argument('--dist', type=Path, default=SOURCE / 'dist')
    arguments = parser.parse_args()
    print(package(arguments.out.resolve(), arguments.tag,
                  nightly_version() if arguments.nightly else version(), arguments.dist.resolve()))
