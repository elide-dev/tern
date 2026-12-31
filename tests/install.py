"""Exercise the plugin packer and the release installer without changing the user's Tern installation."""
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import urllib.parse

source = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('package_plugin', source / 'scripts/package-plugin.py')
package_plugin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package_plugin)
HELPERS = ['broker', 'worker', 'android', 'ios', 'ios-screen']
VERSION = '9.9.9+nightly.20260101.abcdefabcdef'
ARCHIVE = 'elide-tern-macos-arm64.tar.gz'


def raises_exit(call):
    try:
        call()
    except SystemExit:
        return True
    return False


with tempfile.TemporaryDirectory(prefix='tern-install-') as temporary:
    root = Path(temporary).resolve()
    # Helpers small enough to pack here.
    dist = root / 'inputs/dist'
    dist.mkdir(parents=True)
    for name in HELPERS:
        helper = dist / f'elide-tern-{name}'
        helper.write_text('#!/bin/sh\nexit 0\n')
        helper.chmod(0o755)
    (dist / 'elide-tern-ios-screen.LICENSE').write_text('screen licence\n')
    (dist / 'elide-tern-android.LICENSE').write_text('image codec licences\n')
    out = root / 'out'
    archive = package_plugin.package(out, VERSION, dist)
    assert archive == out / ARCHIVE, archive
    # The release holds the package and its checksum only; the installer stays in the repository.
    assert sorted(path.name for path in out.iterdir()) == ['SHA256SUMS', ARCHIVE]

    # The archive is what SHA256SUMS lists, and packing again gives the same bytes.
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    assert (out / 'SHA256SUMS').read_text() == f'{digest}  {ARCHIVE}\n'
    again = package_plugin.package(root / 'again', VERSION, dist)
    assert again.read_bytes() == archive.read_bytes(), 'the archive is not reproducible'

    # Exercise the boundary with the actual compressed bytes, not the input sizes.
    limit = package_plugin.MAX_ARCHIVE_BYTES
    try:
        package_plugin.MAX_ARCHIVE_BYTES = archive.stat().st_size + 1
        package_plugin.package(root / 'below', VERSION, dist)
        package_plugin.MAX_ARCHIVE_BYTES -= 1
        assert raises_exit(lambda: package_plugin.package(root / 'at-limit', VERSION, dist))
        assert not list((root / 'at-limit').iterdir())
    finally:
        package_plugin.MAX_ARCHIVE_BYTES = limit

    # One Tern plugin package, `elide/`, with the helpers in `bin/`.
    with tarfile.open(archive) as tar:
        members = {member.name: member for member in tar.getmembers()}
        assert all(name == 'elide' or name.startswith('elide/') for name in members), sorted(members)
        for name in HELPERS:
            member = members[f'elide/bin/elide-tern-{name}']
            assert member.isfile() and member.mode == 0o755, (name, oct(member.mode))
        for name in ['elide/bin/elide-tern-ios-screen.LICENSE', 'elide/bin/elide-tern-android.LICENSE', 'elide/LICENSE']:
            assert name in members, name
        # Files a checkout may hold but never ships.
        for name in ['elide/config.json', 'elide/tern.d.luau']:
            assert name not in members, name
        manifest = tar.extractfile('elide/plugin.toml').read().decode()
        assert tar.extractfile('elide/window.luau').read() == (source / 'plugin/window.luau').read_bytes()
    original = (source / 'plugin/plugin.toml').read_text()
    assert manifest == original.replace(f'version = "{package_plugin.version()}"', f'version = "{VERSION}"', 1)
    assert manifest != original and f'version = "{VERSION}"\n' in manifest

    # A missing helper is refused.
    partial = root / 'partial'
    shutil.copytree(dist, partial)
    (partial / 'elide-tern-worker').unlink()
    assert raises_exit(lambda: package_plugin.package(root / 'incomplete', VERSION, partial))

    # scripts/install.sh against this release, with a Tern that copies what it installs.
    commands = root / 'commands'
    commands.mkdir()
    uname = commands / 'uname'
    uname.write_text('#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; esac\n')
    uname.chmod(0o755)
    tern = commands / 'tern'
    tern.write_text('''#!/bin/sh
printf '%s\\n' "$*" >> "$TERN_LOG"
case "$1 $2" in
  "plugin dir") echo "$TERN_CONFIG_DIR/plugins" ;;
  "plugin install")
    mkdir -p "$TERN_CONFIG_DIR/plugins"
    rm -rf "$TERN_CONFIG_DIR/plugins/elide"
    cp -Rp "$4" "$TERN_CONFIG_DIR/plugins/elide" ;;
esac
''')
    tern.chmod(0o755)
    log = root / 'tern.log'
    config = root / "config's λ"
    scratch = root / 'tmp'
    scratch.mkdir()

    def run(release=out):
        environment = {
            **os.environ,
            'PATH': f'{commands}:/usr/bin:/bin',
            'ELIDE_TERN_RELEASE_URL': 'file://' + urllib.parse.quote(str(release)),
            'TERN_CONFIG_DIR': str(config),
            'TERN_LOG': str(log),
            'TMPDIR': str(scratch),
        }
        return subprocess.run(['/bin/sh', str(source / 'scripts/install.sh'), 'nightly'], env=environment, cwd=root,
                              capture_output=True, text=True, timeout=30)

    result = run()
    assert result.returncode == 0, result.stderr
    calls = log.read_text().splitlines()
    assert len(calls) == 2 and calls[0].startswith('plugin install --force ') and calls[0].endswith('/elide'), calls
    assert calls[1] == 'plugin dir', calls
    installed = config / 'plugins/elide'
    assert (installed / 'plugin.toml').is_file()
    assert os.access(installed / 'bin/elide-tern-broker', os.X_OK)
    # The package ships the grammar its manifest names; nothing is written to Tern's syntaxes folder.
    assert 'syntaxes = ["syntaxes/Pkl.sublime-syntax"]\n' in manifest
    assert (installed / 'syntaxes/Pkl.sublime-syntax').is_file()
    syntaxes = config / 'syntaxes'
    assert not syntaxes.exists(), list(syntaxes.iterdir())
    assert 'No elide on PATH' in result.stderr, result.stderr
    assert not any(scratch.iterdir()), list(scratch.iterdir())

    # An earlier installer's grammar link, dangling here, is removed; a user's own grammar is kept.
    syntaxes.mkdir()
    grammar = syntaxes / 'Pkl.sublime-syntax'
    grammar.symlink_to(root / 'gone/plugin/syntaxes/Pkl.sublime-syntax')
    assert run().returncode == 0
    assert not grammar.is_symlink() and not grammar.exists()
    grammar.write_text('own grammar\n')
    assert run().returncode == 0
    assert grammar.read_text() == 'own grammar\n'

    # A download that does not match SHA256SUMS installs nothing.
    log.unlink()
    corrupt = root / 'corrupt'
    shutil.copytree(out, corrupt)
    (corrupt / 'SHA256SUMS').write_text(f'{"0" * 64}  {ARCHIVE}\n')
    assert run(corrupt).returncode != 0
    assert not log.exists()

    # Other platforms are refused before Tern is asked.
    uname.write_text('#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo x86_64;; esac\n')
    result = run()
    assert result.returncode != 0 and 'Apple Silicon' in result.stderr, result.stderr
    assert not log.exists()
print('PASS: reproducible plugin package with SHA256SUMS, refused incomplete packs, '
      'install through tern, shipped grammar and legacy link removal, checksum and platform checks')
