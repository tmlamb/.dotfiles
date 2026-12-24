"""Offline checks for a trusted dotfiles index and local history, independent of runtime tests."""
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
    args = ['/usr/bin/bwrap', '--unshare-user', '--unshare-all', '--disable-userns',
            '--die-with-parent', '--new-session', '--clearenv', '--cap-drop', 'ALL',
            '--ro-bind', '/usr', '/usr', '--symlink', 'usr/bin', '/bin',
            '--symlink', 'usr/lib', '/lib', '--symlink', 'usr/lib', '/lib64',
            '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp', '--chdir', '/tmp',
            '--setenv', 'PATH', '/usr/bin', '--setenv', 'HOME', '/tmp',
            '--setenv', 'OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY', '/db']
    for src, dest in mounts:
        args.extend(['--ro-bind', src, dest])
    args.extend(['--remount-ro', '/', '--', *command])
    # Never forward scanner logs, snippets or raw reports to the terminal.
    return sp.run(args, input=data, capture_output=True, timeout=120, env={'PATH': '/usr/bin'})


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
    files = git('ls-files', '-z', '--', 'bin/.local/lib', 'pi-broker/.local/lib',
                'pi/.pi/agent/extensions/zipline.ts').decode().split('\0')
    selected = [name for name in files if name.endswith(('.py', '.mjs', '.ts'))]
    if not selected:
        raise ValueError('no staged sources')
    for name in selected:
        dest = sources / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(git('cat-file', 'blob', ':' + name))
    control = root / 'control'
    control.mkdir()
    (control / 'example.py').write_text('import subprocess\nsubprocess.run("echo fixture", shell=True)\n')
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


def advisories(root):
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
    lock.write_bytes(git('cat-file', 'blob', ':pi/package-lock.json'))
    total, affected = osv(lock, database)
    if affected:
        print(f'REVIEW  OSV-Scanner: {affected} of {total} packages with advisories')
        return False
    print(f'PASS  OSV-Scanner: {total} packages')
    return True


def main():
    os.umask(0o077)
    ok = True
    with tempfile.TemporaryDirectory() as tmp:
        for check in (leaks, static, advisories):
            try:
                if not check(Path(tmp)):
                    ok = False
            except (OSError, sp.SubprocessError, ValueError, KeyError, TypeError) as exc:
                message = str(exc) if type(exc) is ValueError else 'check failed; raw diagnostics withheld'
                print(f'BLOCKED  {check.__name__}: {message}')
                ok = False
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
