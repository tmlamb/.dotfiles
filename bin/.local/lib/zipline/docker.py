"""Explicit Docker leases for single-worktree Zipline sessions. Host only."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'sandbox'))
from docker_session import start, start_time


def tmux(server, *args):
    return subprocess.check_output(['/usr/bin/tmux', '-N', '-S', server, *args],
                                   text=True, timeout=3).removesuffix('\n')


def identity(server, pane, scope):
    if not re.fullmatch(r'%[0-9]+', pane):
        raise ValueError('invalid tmux pane')
    data = tmux(server, 'display-message', '-pt', pane,
                '#{pid}\n#{session_id}\n#{window_linked}\n#{@zipline-workspace}\n#{@zipline-sandbox}')
    pid, sid, linked, workspace, current = data.split('\n', 4)
    if (not pid.isdecimal() or not re.fullmatch(r'\$[0-9]+', sid) or linked != '0'
            or workspace != '1' or current != scope):
        raise ValueError('Docker requires the original unlinked Zipline workspace')
    fields = json.loads(scope)
    checkout = Path(fields['selected'])
    if (fields.get('kind', 'repository') != 'repository' or fields['context'] != ''
            or fields['worktrees'] != [str(checkout)] or fields['network'] not in ('none', 'host')
            or not checkout.is_absolute() or checkout.resolve(strict=True) != checkout):
        raise ValueError('Docker requires a single checkout')
    info = checkout.stat()
    # Never silently reuse a previous engine profile (including the old 512 MiB store).
    profile = 'filtered-egress-v2' if fields['network'] == 'host' else 'on-demand-v1'
    key = json.dumps([profile, pid, start_time(pid), sid, scope, info.st_dev, info.st_ino])
    return int(pid), sid, checkout, fields['network'], hashlib.sha256(key.encode()).hexdigest(), (info.st_dev, info.st_ino)


def acquire(server, pane, scope, worker, *args, preflight=None):
    """Serialize concurrent pane requests. Never silently reuse a changed scope."""
    expected = identity(server, pane, scope)
    pid, sid, checkout, network, key, (device, inode) = expected
    runtime = Path('/run/user') / str(os.getuid())
    # One advisory byte per session. No per-pane lock files or stale locks
    # when the requesting shell is killed. Held through Type=notify readiness.
    with open(runtime / 'zipline-docker.lock', 'a',
              opener=lambda path, flags: os.open(path, flags | os.O_NOFOLLOW, 0o600)) as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX, 1, int(sid[1:]))
        if identity(server, pane, scope) != expected:
            raise ValueError('Docker session changed during startup')
        record = tmux(server, 'show-options', '-qv', '-t', sid, '@zipline-docker')
        if record:
            if not re.fullmatch(r'[a-f0-9]{32}:' + key, record):
                raise ValueError('Docker scope changed; recreate the Zipline session')
            token = record.split(':')[0]
            directory = runtime / ('sandbox-docker.' + token)
            if directory.exists():
                # Never probe a dormant listener or start a second engine over
                # an active one. Only a confirmed dead unit can be replaced.
                state = subprocess.check_output([
                    '/usr/bin/systemctl', '--user', 'show', '--property=ActiveState',
                    '--value', directory.name + '.service'], text=True, timeout=3).strip()
                if state == 'active':
                    digest = hashlib.sha256(os.fsencode(checkout)).hexdigest()
                    endpoint = directory / f'{network}-{digest}' / 'engine.sock'
                    if not endpoint.is_socket() or endpoint.is_symlink():
                        raise RuntimeError('active Docker session has no usable socket; check the service')
                    return token
                if state not in ('inactive', 'failed'):
                    raise RuntimeError('Docker service is transitioning; retry in a new shell')
        if preflight is not None:
            preflight(network)
        token = secrets.token_hex(16)
        # Compare option values inside tmux. Never interpolate checkout text
        # into a hook or evaluate the scope as a tmux format.
        tmux(server, 'set-option', '-t', sid, '@zipline-docker-scope', scope,
             ';', 'set-option', '-t', sid, '@zipline-docker', token + ':' + key)
        try:
            start(token, pid, checkout, network, worker, server, sid, checkout,
                  str(device), str(inode), *args)
        except subprocess.CalledProcessError as error:
            # A failed first launch has no reusable engine.
            if not record and tmux(server, 'show-options', '-qv', '-t', sid, '@zipline-docker') == token + ':' + key:
                tmux(server, 'set-option', '-ut', sid, '@zipline-docker',
                     ';', 'set-option', '-ut', sid, '@zipline-docker-scope')
            raise RuntimeError(f'engine startup failed; see journalctl --user -u sandbox-docker.{token}.service') from error
        if identity(server, pane, scope) != expected:
            raise ValueError('Docker session changed during startup')
        return token


def bind_lifetime(session, server, sid):
    """The server pidfd covers server death. Hooks cover closure and scope changes."""
    if not re.fullmatch(r'\$[0-9]{1,8}', sid):
        raise ValueError('invalid tmux session')
    # session-closed executes globally, after the session options are gone.
    # Filter by numeric hook_session, not a reusable name or the active client.
    # No checkout text, shell invocation, polling or attached control client.
    suffix = '[' + str(1900000000 + int(sid[1:])) + ']'
    closed = 'session-closed' + suffix
    changed = 'after-set-option' + suffix
    channel = 'zipline-docker-' + sid[1:]
    stop = f'wait-for -S {channel} ; set-hook -gu {closed} ; set-hook -gu {changed}'
    drift = '#{||:#{!=:#{@zipline-workspace},1},#{!=:#{@zipline-sandbox},#{@zipline-docker-scope}}}'
    hooks = {
        closed: f'if-shell -F "#{{==:#{{hook_session}},\\{sid}}}" {{ {stop} }}',
        changed: (f'if-shell -F "#{{&&:#{{==:#{{session_id}},\\{sid}}},{drift}}}" '
                  f'{{ set-option -t "\\{sid}" @zipline-docker revoked ; {stop} }}'),
    }
    # Local hooks shadow the global array. Never replace a user hook or
    # silently start without revocation. Reuse our hooks after a crash.
    if tmux(server, 'show-hooks', '-t', sid, 'after-set-option'):
        raise RuntimeError('local tmux hook masks Docker scope revocation')
    for index, command in hooks.items():
        previous = tmux(server, 'show-hooks', '-g', index).strip()
        if previous not in (index, index + ' ' + command.replace('\\$', '$')):
            raise RuntimeError('tmux Docker lifetime hook already in use')
    tmux(server, 'set-hook', '-g', closed, hooks[closed], ';', 'set-hook', '-g', changed, hooks[changed])
    # Cover closure or policy changes between acquiring the lease and
    # registering the hooks, before making the activation socket available.
    if tmux(server, 'display-message', '-pt', sid + ':', '#{session_id}:' + drift) != sid + ':0':
        tmux(server, 'set-hook', '-gu', closed, ';', 'set-hook', '-gu', changed)
        raise RuntimeError('Zipline session changed during Docker startup')
    session.spawn('tmux session', ['/usr/bin/tmux', '-N', '-S', server, 'wait-for', channel],
                  session.runtime / 'tmux.log', stop_on_success=True)
