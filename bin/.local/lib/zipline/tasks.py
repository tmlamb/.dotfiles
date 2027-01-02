"""Host-only delegated task registry and bounded orchestrator transport."""
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time

LIB = Path(__file__).resolve().parent
HOME = Path.home()
STATE = HOME / '.local/state/zipline/tasks'
ALLOW = HOME / '.config/zipline/delegates'
MAX_TASKS = 3
MAX_REQUEST = 32768


def inventory(root):
    if not ALLOW.is_file():
        return []
    result = []
    for line in ALLOW.read_text().splitlines():
        name = line.strip()
        if not name or name.startswith('#'):
            continue
        if not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}', name) or name in ('dotfiles', 'zipline-orchestrator'):
            raise ValueError('invalid repository allowlist')
        repo = root / name
        bare = repo / '.bare'
        if (bare.is_dir() and bare.resolve() == bare and bare.stat().st_uid == os.getuid()
                and repo.stat().st_uid == os.getuid() and (repo / '.git').is_file()
                and not (repo / '.git').is_symlink()):
            result.append(name)
    return sorted(set(result))


def save(task):
    path = STATE / (task['id'] + '.json')
    tmp = path.with_suffix('.tmp')
    with tmp.open('w') as file:
        json.dump(task, file)
        file.flush()
        os.fsync(file.fileno())
    tmp.replace(path)


def summary(task):
    return {k: task[k] for k in ('id', 'repositories', 'branch', 'state', 'session', 'pulls', 'checked', 'review', 'cleaned') if k in task}


def run(*args, data=''):
    return subprocess.run(args, check=True, input=data, stdout=subprocess.PIPE, text=True,
                          cwd=HOME, timeout=720).stdout.strip()


def provision(root, task, prompt):
    key = task['id']
    for name in task['repositories']:
        tree = json.loads(run(HOME / '.local/bin/node', LIB / 'bridge.mts', 'git', 'task-tree', root / name, key))
        task['trees'].append(tree)
        save(task)
    trees = task['trees']
    selected = trees[0]['worktree_dir'] if len(trees) == 1 else str(root / ('agent-' + key))
    manifest = dict(version=1, type='context', name='agent-' + key, branch=task['branch'],
                    repos=[dict(repo_root=t['repo_root'], worktree_dir=t['worktree_dir']) for t in trees])
    task['selected'] = selected
    save(task)
    with (STATE / (key + '.prompt')).open('x') as file:
        file.write((LIB / 'worker.md').read_text() + '\nUser request:\n' + prompt)
    sid = run('/usr/bin/bash', '-p', LIB / 'host.sh', 'task-launch', root, key, selected,
              data=json.dumps(manifest)).splitlines()[-1]
    if not re.fullmatch(r'\$[0-9]+', sid):
        raise ValueError('missing worker session')
    task['session'] = sid
    disk = run('/usr/bin/tmux', 'show-options', '-qv', '-t', sid, '@zipline-vm')
    if not re.fullmatch('[a-f0-9]{64}', disk):
        raise ValueError('missing worker disk')
    task['disk'] = disk
    task['state'] = 'launched'
    save(task)


def refresh(tasks):
    # Never authorize deletion from these observations. A missing PR may
    # represent a member that was not published or a lost API response.
    failed = False
    for task in tasks:
        if task['state'] != 'launched':
            continue
        try:
            pulls = json.loads(run(HOME / '.local/bin/node', LIB / 'bridge.mts', 'task-check', task['disk'], task['id']))
        except (OSError, subprocess.SubprocessError, ValueError):
            failed = True
            continue
        with (STATE / 'lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            current = json.loads((STATE / (task['id'] + '.json')).read_text())
            if current['state'] == 'launched':
                current.update(pulls=pulls, checked=int(time.time()))
                save(current)
    if failed:
        raise ValueError('one or more PR checks failed; previous observations retained')


def reap(root, selected=None):
    # Serialize with retirement, but don't block unrelated broker requests
    # while GitHub, shutdown and the trusted offline inspection run.
    if selected is not None and not re.fullmatch('[0-9a-f]{16}', selected):
        raise ValueError('invalid task ID')
    if str(LIB) not in sys.path:
        sys.path.insert(0, str(LIB))  # isolated host Python (-I)
    from task_cleanup import cleanup, Review
    with (STATE / 'cleanup.lock').open('a') as guard:
        fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        allowed = inventory(root)
        results = []
        for path in STATE.glob('*.json'):
            task = json.loads(path.read_text())
            key = task['id']
            if selected and key != selected:
                continue
            if (task['state'] != 'launched' or path.name != key + '.json' or
                    not set(task['repositories']).issubset(allowed)):
                continue
            try:
                pulls = json.loads(run(HOME / '.local/bin/node', LIB / 'bridge.mts', 'task-check', task['disk'], key))
                task.update(pulls=pulls, checked=int(time.time()))
                if any(p['state'] == 'closed' for p in pulls):
                    raise Review('closed without merge')
                if pulls and all(p['state'] == 'merged' for p in pulls):
                    cleanup(root, task, reviewed=bool(selected))
                    task = dict(id=key, repositories=task['repositories'], branch=task['branch'],
                                state='retired', pulls=pulls, cleaned=int(time.time()))
                    (STATE / (key + '.prompt')).unlink(missing_ok=True)
            except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
                # No guest-controlled text, process arguments or host paths in broker summaries.
                print(f'zipline: {key}: {error}', file=sys.stderr)
                task['review'] = str(error) if isinstance(error, Review) else 'Cleanup blocked; inspect host logs and workspace'
            with (STATE / 'lock').open('a') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                save(task)
            results.append(summary(task))
        if selected and not results:
            raise ValueError('unknown or unauthorized launched task')
        return results


def dispatch(root, args, prompt='', *, host=False):
    if args == ['repos']:
        return inventory(root)
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    if host and args[:1] == ['cleanup'] and len(args) in (1, 2):
        return reap(root, args[1] if len(args) == 2 else None)
    with (STATE / 'lock').open('a') as lock, (STATE / 'cleanup.lock').open('a') as guard:
        fcntl.flock(lock, fcntl.LOCK_EX)
        tasks = [json.loads(p.read_text()) for p in STATE.glob('*.json')]
        active = [t for t in tasks if t['state'] != 'retired']
        if args == ['list']:
            return [summary(t) for t in active]
        if host and args == ['check']:
            fcntl.flock(lock, fcntl.LOCK_UN)
            refresh(active)
            return dispatch(root, ['list'])
        if host and len(args) == 2 and args[0] == 'retire':
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for task in active:
                if task['id'] == args[1]:
                    if task['state'] == 'provisioning' and task.get('pid') and Path('/proc', str(task['pid'])).exists():
                        raise ValueError('task still provisioning; stop its launcher before retiring')
                    (STATE / (task['id'] + '.prompt')).unlink(missing_ok=True)
                    task['state'] = 'retired'
                    save(task)
                    return summary(task)
            raise ValueError('unknown active task')
        if not 2 <= len(args) <= 9 or args[0] != 'create':
            raise ValueError('use task repos | list | create REPO... < request.txt | check | cleanup [ID] | retire ID')
        repos = args[1:]
        if len(set(repos)) != len(repos) or not set(repos).issubset(inventory(root)):
            raise ValueError('duplicate or unauthorized repository')
        if not prompt.strip() or len(prompt.encode()) > 16384 or '\0' in prompt:
            raise ValueError('expected a nonempty request up to 16 KiB')
        if len(active) >= MAX_TASKS:
            raise ValueError('task limit reached; review and retire old tasks on the host')
        key = secrets.token_hex(8)
        if (STATE / (key + '.json')).exists():
            raise ValueError('task ID collision')
        task = dict(id=key, repositories=repos, state='provisioning', branch='agent/' + key, trees=[], pid=os.getpid())
        save(task)
    try:
        provision(root, task, prompt)
    except Exception:
        task['state'] = 'failed'
        save(task)
        raise
    return summary(task)


def serve(root, vm, cli):
    # This process is started only by the dedicated host pane. Neither the VM
    # ID nor the tmux server, workspace root or command is supplied by the guest.
    command = [HOME / '.local/bin/node', cli, 'exec', '--sock', vm, '--']
    env = dict(HOME=str(HOME), PATH='/usr/bin', XDG_CACHE_HOME=f'/run/user/{os.getuid()}/zipline-vm')
    reader = 'mkdir -p /run/tasks; mkfifo /run/tasks/requests; exec cat <>/run/tasks/requests'
    with subprocess.Popen([*command, 'bash', '-ec', reader], env=env, stdout=subprocess.PIPE) as proc:
        try:
            while line := proc.stdout.readline(MAX_REQUEST + 1):
                if len(line) > MAX_REQUEST or not line.endswith(b'\n'):
                    return
                msg = json.loads(line)
                if (not isinstance(msg, dict) or not isinstance(msg.get('id'), str)
                        or not re.fullmatch('[a-f0-9]{24}', msg['id'])):
                    return
                args, prompt = msg.get('args'), msg.get('prompt', '')
                if not isinstance(args, list) or not all(isinstance(s, str) for s in args) or not isinstance(prompt, str):
                    return
                try:
                    result = {'result': dispatch(root, args, prompt)}
                except ValueError:
                    result = {'error': 'Request rejected. Check repository allowlist, prompt and active task limit.'}
                except (OSError, subprocess.SubprocessError, IndexError):
                    result = {'error': 'Task failed. Inspect zipline task list and host logs.'}
                reply = json.dumps(result)
                subprocess.run([*command, 'bash', '-ec', 'printf "%s" "$2" > "$1.tmp"; mv "$1.tmp" "$1"',
                                'reply', '/run/tasks/' + msg['id'], reply], env=env, check=True, timeout=10,
                               stdout=subprocess.DEVNULL)
                time.sleep(.25)
        finally:
            proc.kill()


if __name__ == '__main__':
    os.umask(0o077)
    mode, directory, *arguments = sys.argv[1:]
    try:
        if mode == 'serve':
            os.environ['ZIPLINE_WORKSPACES'] = directory
            serve(Path(directory), *arguments)
        elif mode == 'cli':
            request = sys.stdin.read(16385) if arguments[:1] == ['create'] and not sys.stdin.isatty() else ''
            print(json.dumps(dispatch(Path(directory), arguments, request, host=True), indent=2))
    except (ValueError, OSError, subprocess.SubprocessError, IndexError) as error:
        sys.exit(f'zipline: {error}')
