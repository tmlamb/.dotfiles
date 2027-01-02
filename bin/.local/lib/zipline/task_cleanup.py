"""Host-only, fail-closed cleanup of a single delegated workspace."""
from contextlib import ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time

LIB = Path(__file__).resolve().parent
HOME = Path.home()
NODE = HOME / '.local/bin/node'
SANDBOX = HOME / '.local/state/sandbox'


class Review(ValueError):
    """Only static, broker-safe explanations may be used here."""


def require(ok, reason):
    if not ok:
        raise Review(reason)


def command(*args, data='', timeout=60):
    return subprocess.run(args, input=data, stdout=subprocess.PIPE, check=True, text=True,
                          cwd=HOME, timeout=timeout).stdout.rstrip('\n')


def bridge(*args, data=''):
    return command(NODE, LIB / 'bridge.mts', *args, data=data, timeout=300)


def git(path, *args):
    return bridge('git', 'exec', '-C', path, *args)


def regular(path):
    info = path.lstat()
    require(path.is_file() and path.resolve() == path and info.st_uid == os.getuid() and info.st_nlink == 1,
            'unsafe task metadata')
    return info


def lock_dir(stack, path):
    fd = os.open(path, os.O_DIRECTORY | os.O_NOFOLLOW)
    stack.callback(os.close, fd)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    require(path.resolve() == path and path.stat().st_uid == os.getuid() and os.path.samestat(os.fstat(fd), path.stat()),
            'workspace changed under lock')


def audit_heads(output, branch, trees, context, published):
    lines = output.splitlines()
    if context:
        for name in ('AGENTS.md', '.zipline.json'):
            path = context / name
            regular(path)
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            require(lines and lines.pop(0) == f'{digest}  {name}', 'context files changed')
    require(len(lines) == len(trees), 'incomplete guest audit')
    heads = []
    for line, tree in zip(lines, trees):
        ref, _, head = line.partition(' ')
        require(ref == branch and re.fullmatch('[a-f0-9]{40}', head), 'unexpected guest branch')
        require(tree['repo'] in published or head == tree['commit'], 'unpublished context member')
        heads.append(head)
    return heads


def stopped(key):
    return command('/usr/bin/systemctl', '--user', 'show', '-p', 'LoadState', '--value',
                   f'zipline-vm-{key}.service') == 'not-found'


def session_guard(task, pin, scope, reviewed):
    sid = task['session']
    require(re.fullmatch(r'\$[0-9]+', sid) and pin['session'] == sid, 'session identity changed')
    expected = {'session_id': sid, '@zipline-vm': task['disk'], '@zipline-vm-owner': pin['owner'],
                'ZIPLINE_VM_ID': pin['vm'], '@zipline-delegation': task['id'], 'session_attached': '0',
                'session_grouped': '0', 'session_windows': str(len(task['trees']) + 2)}
    require(all(re.fullmatch('[0-9a-f-]{36}', pin[k]) for k in ('vm', 'owner')), 'invalid VM owner')
    # Even a reviewed session must not be revisited during the checks.
    expected['session_last_attached'] = (command('/usr/bin/tmux', 'display-message', '-pt', sid + ':',
                                                '#{session_last_attached}') if reviewed else '')
    require(re.fullmatch('[0-9]*', expected['session_last_attached']), 'invalid tmux attachment state')
    fmt = '|'.join('#{' + k + '}' for k in expected)
    value = '|'.join(expected.values())
    observed = command('/usr/bin/tmux', 'display-message', '-pt', sid + ':', fmt + '|#{@zipline-sandbox}')
    require(observed.startswith(value + '|') and json.loads(observed[len(value)+1:]) == scope,
            'attached, previously visited or changed worker session')
    panes = command('/usr/bin/tmux', 'list-panes', '-st', sid, '-F',
                    '#{window_linked}:#{window_panes}:#{pane_dead}:#{@zipline-working}:#{@zipline-pi}:#{pane_id}').splitlines()
    require(len(panes) == len(task['trees']) + 2 and all(re.fullmatch(r'0:1:0::1?:%\d+', p) for p in panes)
            and sum('::1:' in p for p in panes) == 1, 'worker busy or pane layout changed')
    # Recheck the nonce and attachment inside tmux's command queue, not by name.
    return '#{==:' + fmt + ',' + value + '}', panes


def host_tree(root, tree, branch, context):
    path = Path(tree['worktree_dir'])
    require(git(path, 'symbolic-ref', 'HEAD') == 'refs/heads/' + branch and
            git(path, 'rev-parse', 'HEAD') == tree['commit'], 'host branch changed')
    require(not git(path, 'status', '--porcelain', '--ignored', '--untracked-files=all', '--ignore-submodules=none'),
            'host checkout has changes')
    admin = Path(git(path, 'rev-parse', '--absolute-git-dir'))
    require(not any((admin / name).exists() for name in ('locked', 'rebase-merge', 'rebase-apply', 'sequencer',
                'MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'index.lock')), 'host worktree locked or operation pending')
    require(bridge('contexts', root, path) == (str(context) if context else ''), 'worktree shared or context changed')


def cleanup(root, task, reviewed=False):
    key, disk, branch = task['id'], task['disk'], task['branch']
    require(re.fullmatch('[a-f0-9]{16}', key) and re.fullmatch('[a-f0-9]{64}', disk) and branch == 'agent/' + key,
            'invalid task identity')
    trees = sorted((dict(t) for t in task['trees']), key=lambda t: t['worktree_dir'])
    paths = [t['worktree_dir'] for t in trees]
    require(paths and paths == sorted(str(root / n / ('agent-' + key)) for n in task['repositories']) and
            all(Path(t['worktree_dir']).parent == Path(t['repo_root']) for t in trees), 'unexpected task checkout')
    context = root / ('agent-' + key) if len(paths) > 1 else None
    scope = dict(workspaces=str(root), selected=str(context or paths[0]), context=str(context or ''), worktrees=paths, backend='vm')
    require(scope['selected'] == task['selected'], 'task selection changed')
    directory = SANDBOX / 'vms' / disk
    image = directory / 'root.ext4'

    def metadata(suffix):
        path = directory / ('root.ext4.' + suffix + '.json')
        regular(path)
        return json.loads(path.read_text())

    with ExitStack() as stack:
        lock_dir(stack, directory)
        if context:
            lock_dir(stack, context)
        require((directory / 'root.ext4.owner.json').is_file(), 'missing original worker ownership record')
        pin = metadata('owner')
        require(pin['session'] == task['session'], 'worker session changed')
        pulls = metadata('task')
        published = {p['repo'] for p in pulls}
        require(pulls and len(pulls) == len(published), 'missing or duplicate PR records')

        def validate():
            info = regular(image)
            require(pin['disk'] == f'{info.st_dev}:{info.st_ino}' and pin == metadata('owner') and pulls == metadata('task'),
                    'worker disk or PR records changed')
            shared = bridge('related', directory.parent, disk, data=json.dumps({'selected': scope['selected'], 'worktrees': paths}))
            require(not shared, 'another VM also uses this workspace')
            state, sources = bridge('launch-plan', directory, data=json.dumps(scope)).split('\t', 1)
            require(state == 'current' and json.loads(sources) == pin['sources'], 'workspace identity changed')
            if context:
                require({p.name for p in context.iterdir()} == {'AGENTS.md', '.zipline.json'}, 'extra context files')
            for tree, source in zip(trees, pin['sources'][-len(trees):], strict=True):
                require(source['path'] == tree['worktree_dir'] and source['branch'] == branch, 'task branch changed')
                tree['repo'] = source['repo']
                host_tree(root, tree, branch, context)
            return f'{info.st_dev}:{info.st_ino}:{info.st_ctime_ns}'

        validate()
        members = [dict(repo=t['repo'], branch=branch, base=t['base']) for t in trees]

        def branches(heads, action='verify'):
            bridge('task-branches', action, data=json.dumps(dict(members=members, heads=heads, pulls=pulls)))

        live = None
        if not stopped(disk):
            guard = session_guard(task, pin, scope, reviewed)
            version = json.loads((LIB / 'runtime.json').read_text())['gondolin']['version']
            cli = SANDBOX / ('gondolin-' + version) / 'node_modules/.bin/gondolin'

            def inspect():
                try:
                    result = command('/usr/bin/env', '-i', f'HOME={HOME}', 'PATH=/usr/bin',
                                     f'XDG_CACHE_HOME=/run/user/{os.getuid()}/zipline-vm', NODE, cli, 'exec', '--sock',
                                     pin['vm'], '--', 'bash', '-ec', (LIB / 'guest/task-audit').read_text(), 'live',
                                     scope['context'], *paths, timeout=30)
                except subprocess.SubprocessError as error:
                    raise Review('guest checkout, editor buffers or live inspection need review') from error
                return audit_heads(result, branch, trees, context, published)

            live = inspect()
            branches(live)
            validate()
            require(inspect() == live and session_guard(task, pin, scope, reviewed) == guard, 'worker changed during checks')
            sid = task['session']
            command('/usr/bin/tmux', 'if-shell', '-F', '-t', sid + ':', guard[0], 'kill-session -t ' + sid)
            for _ in range(90):
                if stopped(disk):
                    break
                time.sleep(.5)
        require(stopped(disk), 'worker has not stopped')
        token = validate()
        require(metadata('origin').get('stoppedAtMtime') == str(image.stat().st_mtime_ns), 'unclean VM shutdown')
        # An independently stopped or reopened VM no longer has a live owner
        # to check. Auto-retry only the exact disk we stopped ourselves.
        checkpoint = directory / 'root.ext4.cleanup.json'
        if live is not None:
            with checkpoint.open('x') as file:
                json.dump({'token': token, 'heads': live}, file)
        elif checkpoint.exists():
            regular(checkpoint)
            saved = json.loads(checkpoint.read_text())
            require(saved['token'] == token, 'worker disk changed since cleanup stopped it')
            live = saved['heads']
        else:
            require(reviewed, 'worker was stopped outside cleanup; review before removal')
        result = command('/usr/bin/bash', '-p', LIB / 'vm.sh', 'audit', disk, timeout=180)
        heads = audit_heads(result, branch, trees, context, published)
        require(live is None or heads == live, 'guest changed during shutdown')
        branches(heads)
        require(stopped(disk) and token == validate(), 'disk changed during audit')
        branches(heads, 'remove')
        require(stopped(disk) and token == validate(), 'workspace changed during remote cleanup')
        for tree in trees:
            bare = Path(tree['repo_root']) / '.bare'
            host_tree(root, tree, branch, context)
            git(bare, 'worktree', 'remove', '--', tree['worktree_dir'])
            git(bare, 'update-ref', '--no-deref', '-d', 'refs/heads/' + branch, tree['commit'])
        if context:
            audit_heads(result, branch, trees, context, published)
            for name in ('.zipline.json', 'AGENTS.md'):
                (context / name).unlink()
            context.rmdir()
        require(stopped(disk), 'VM restarted')
        bridge('reset', directory, 'd', token)
