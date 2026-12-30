"""Offline checks for a trusted dotfiles index and local history, independent of runtime tests."""
import argparse
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SEMGREP = Path.home() / '.local/share/uv/tools/semgrep'
CACHE = Path.home() / '.cache/dotfiles-osv'
GIT = ['/usr/bin/git', '--no-lazy-fetch', '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null']


def scan(command, mounts=(), data=b''):
    # No checkout, home, service sockets, provider credentials or internet.
    args = ['/usr/bin/systemd-run', '--user', '--pipe', '--wait', '--collect', '--quiet',
            '--expand-environment=no', '-p', 'PrivateNetwork=yes', '-p', 'PrivateDevices=yes',
            '-p', 'PrivatePIDs=yes', '-p', 'NoNewPrivileges=yes', '-p', 'RestrictNamespaces=yes',
            '-p', 'TemporaryFileSystem=/:ro', '-p', 'TemporaryFileSystem=/tmp', '-p', 'WorkingDirectory=/tmp',
            '-p', 'BindReadOnlyPaths=/usr /usr/bin:/bin /usr/lib:/lib /usr/lib:/lib64', '-p', 'RuntimeMaxSec=120']
    for src, dest in mounts:
        if any(c in str(src) + str(dest) for c in ' \t\n:\\%'):
            raise ValueError('unsupported scanner path')
        args.extend(['-p', f'BindReadOnlyPaths={src}:{dest}'])
    args.extend(['--', '/usr/bin/env', '-i', 'PATH=/usr/bin', 'HOME=/tmp',
                 'OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY=/db', *command])
    # Never forward scanner logs, snippets or raw reports to the terminal.
    return sp.run(args, input=data, capture_output=True, timeout=130, env={'PATH': '/usr/bin', 'XDG_RUNTIME_DIR': f'/run/user/{os.getuid()}'})


def git(*args):
    return sp.check_output([*GIT, *args], cwd=ROOT, stderr=sp.DEVNULL, timeout=90)


def leaks(_root):
    command = ['gitleaks', 'stdin', '--redact=100', '--ignore-gitleaks-allow', '--no-banner',
               '--no-color', '--exit-code=10', '--report-format=json', '--report-path=-']
    canary = b'gh' + b'p_' + b'2RJnhMe7Lzjx94cT8KcZNxYwR21LF4qPd6Uh'
    probe = scan(command, data=b'token = "' + canary + b'"\n')
    if probe.returncode != 10 or canary in probe.stdout + probe.stderr:
        raise ValueError('Gitleaks detection/redaction control failed')
    if git('rev-parse', '--is-shallow-repository').strip() != b'false':
        raise ValueError('full history required')
    flags = ['--no-color', '--no-ext-diff', '--no-textconv', '--no-renames']
    ok = True
    for label, args in [('staged', ['diff', '--cached']),
                        ('history', ['log', '--all', '--full-history', '--diff-merges=first-parent', '-p'])]:
        result = scan(command, data=git(*args, *flags))
        if result.returncode not in (0, 10):
            raise ValueError('Gitleaks scan failed')
        if result.returncode == 10:
            print(f'REVIEW  Gitleaks {label}: {len(json.loads(result.stdout))} findings (details withheld)')
            ok = False
        else:
            print(f'PASS  Gitleaks {label}')
    return ok


def static(root):
    # Use blobs directly, not checkout filters, untracked files or symlink targets.
    sources = root / 'sources'
    updater = 'bin/.local/scripts/pi-update'
    files = git('ls-files', '-z', '--', 'bin/.local/lib', 'pi-broker/.local/lib',
                'pi/.pi/agent/extensions', updater).decode().split('\0')
    selected = [name for name in files if name.endswith(('.py', '.js', '.mjs', '.cjs', '.ts', '.mts')) or name == updater]
    required = {updater, 'pi/.pi/agent/extensions/zipline.ts', 'bin/.local/lib/sandbox/doctor.py'}
    if not required.issubset(selected):
        raise ValueError('missing indexed updater, Zipline extension or doctor helper')
    for name in selected:
        # Use language suffixes recognized by all supported Semgrep versions.
        suffix = '.py' if name == updater else '.ts' if name.endswith('.mts') else '.js' if name.endswith('.cjs') else ''
        dest = sources / (name + suffix)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(git('cat-file', 'blob', ':' + name))
    control = root / 'control'
    control.mkdir()
    (control / 'example.py').write_text('import subprocess as sp\nsp.run("echo fixture", shell=True)\n')
    (control / 'example.ts').write_text('import child_process from "child_process"; child_process.exec("echo fixture");\n')
    for folder in (control, sources):
        result = scan([SEMGREP / 'bin/semgrep', 'scan', '--metrics=off', '--disable-version-check',
                       '--no-git-ignore', '--disable-nosem', '--strict', '--json', '--config=/rules.yml', '/src'],
                      [(SEMGREP, SEMGREP), (Path('/etc/ssl/certs/ca-certificates.crt').resolve(),
                       '/etc/ssl/certs/ca-certificates.crt'), (ROOT / 'tests/release-rules.yml', '/rules.yml'),
                       (folder, '/src')])
        if result.returncode:
            raise ValueError('Semgrep unavailable or failed')
        report = json.loads(result.stdout)
        count = 2 if folder == control else len(selected)
        if report['errors'] or len(report['paths']['scanned']) != count:
            raise ValueError('incomplete Semgrep scan')
        if folder == control:
            if len(report['results']) != 2:
                raise ValueError('Semgrep detection control failed')
        elif report['results']:
            print(f"REVIEW  Semgrep: {len(report['results'])} findings (details withheld)")
            return False
    print(f'PASS  Semgrep: {len(selected)} indexed source files')
    return True


def osv(lock, database):
    result = scan(['osv-scanner', 'scan', 'source', '--offline', '--offline-vulnerabilities',
                   '--all-packages', '--format=json', '--lockfile=/tmp/package-lock.json'],
                  [(database, '/db/osv-scalibr/npm/all.zip'), (lock, '/tmp/package-lock.json')])
    if result.returncode not in (0, 1):
        raise ValueError('OSV-Scanner failed; verify the local database')
    packages = [pkg for record in json.loads(result.stdout)['results'] for pkg in record['packages']]
    if not packages:
        raise ValueError('OSV-Scanner reported no packages')
    affected = [pkg for pkg in packages if pkg.get('vulnerabilities')]
    if result.returncode != int(bool(affected)):
        raise ValueError('OSV-Scanner status disagrees with report')
    return len(packages), len(affected)


def managed_lock(home):
    # Load only the selected official installation's lockfile, not its CLI,
    # account files or the entire install tree. Reject redirected paths.
    sys.path.insert(0, str(ROOT / 'bin/.local/lib/sandbox'))
    from doctor import SDK, managed_version, read_file
    install = home / '.pi/agent/install'
    if install.resolve(strict=True) != install:
        raise ValueError('unexpected managed Pi installation link')
    release = managed_version(home)
    lock = install / 'releases' / release / 'package-lock.json'
    if lock.resolve(strict=True) != lock:
        raise ValueError('unexpected managed Pi lockfile link')
    contents = read_file(lock)
    if json.loads(contents)['packages']['node_modules/' + SDK]['version'] != release:
        raise ValueError('managed Pi lockfile disagrees with selected release')
    return release, contents


def advisories(root, managed=False):
    # Verify detection with an invented package and a matching local OSV entry.
    lock = root / 'package-lock.json'
    lock.write_text(json.dumps({'name': 'test', 'lockfileVersion': 3,
                               'packages': {'node_modules/fixture': {'version': '1.0.0'}}}))
    fixture = root / 'test.zip'
    with zipfile.ZipFile(fixture, 'w') as archive:
        archive.writestr('TEST-1.json', json.dumps({
            'id': 'TEST-1', 'modified': '2025-01-01T00:00:00Z',
            'affected': [{'package': {'ecosystem': 'npm', 'name': 'fixture'}, 'versions': ['1.0.0']}],
        }))
    if osv(lock, fixture) != (1, 1):
        raise ValueError('OSV detection control failed')
    print('PASS  OSV-Scanner synthetic advisory')
    database = CACHE / 'osv-scalibr/npm/all.zip'
    if not database.is_file() or not 0 <= time.time() - database.stat().st_mtime <= 7 * 86400:
        raise ValueError('missing or stale offline npm database; see docs/sandbox-recovery.md')
    if managed:
        version, contents = managed_lock(Path.home())
        lock.write_text(contents)
        label = 'managed Pi ' + version
    else:
        lock.write_bytes(git('cat-file', 'blob', ':pi/package-lock.json'))
        label = 'indexed extension'
    total, affected = osv(lock, database)
    if affected:
        print(f'REVIEW  OSV-Scanner ({label}): {affected} of {total} packages with advisories')
        return False
    print(f'PASS  OSV-Scanner ({label}): {total} packages')
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--managed-pi', action='store_true',
                        help='only scan the selected managed Pi lockfile, independently of Git')
    args = parser.parse_args()
    os.umask(0o077)
    ok = True
    with tempfile.TemporaryDirectory() as tmp:
        def runtime(root):
            return advisories(root, managed=True)

        for check in ((runtime,) if args.managed_pi else (leaks, static, advisories)):
            try:
                if not check(Path(tmp)):
                    ok = False
            except (OSError, sp.SubprocessError, ValueError, KeyError, TypeError, ImportError, RecursionError) as exc:
                message = str(exc) if type(exc) is ValueError else 'check failed; raw diagnostics withheld'
                print(f'BLOCKED  {check.__name__}: {message}')
                ok = False
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
