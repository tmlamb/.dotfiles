"""One foreground workstation loopback grant from a trusted tmux window."""
import asyncio
import errno
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from docker import identity, tmux
from forward import relay


def endpoint(server, pane):
    scope = tmux(server, 'display-message', '-pt', pane, '#{@zipline-sandbox}')
    _, sid, checkout, network, key, _ = identity(server, pane, scope)
    record = tmux(server, 'show-options', '-qv', '-t', sid, '@zipline-docker')
    if not re.fullmatch('[a-f0-9]{32}:' + key, record):
        raise ValueError('No matching Docker session. Open a workspace shell first.')
    digest = hashlib.sha256(os.fsencode(checkout)).hexdigest()
    directory = Path(f'/run/user/{os.getuid()}/sandbox-docker.{record[:32]}/{network}-{digest}')
    if not (directory / 'forward.sock').is_socket():
        raise ValueError('Start Docker in a workspace shell first. Older sessions need recreation.')
    return directory


async def serve(port):
    slots = asyncio.Semaphore(64)

    async def client(reader, writer):
        if slots.locked():
            writer.close()
            return
        async with slots:
            try:
                remote = await asyncio.wait_for(asyncio.open_unix_connection('forward.sock'), 2)
                remote[1].write(port.to_bytes(2, 'big'))
                await relay((reader, writer), remote)
            except OSError:
                writer.close()

    # Only bytes cross the bridge. Never pass the host TCP socket into Docker.
    reader, writer = await asyncio.wait_for(asyncio.open_unix_connection('forward.sock'), 2)
    writer.write(b'\0\0')
    if await asyncio.wait_for(reader.read(1), 3) != b'1':
        raise ValueError('Docker bridge unavailable')
    listener = await asyncio.start_server(client, '127.0.0.1', port)
    try:
        print(f'Forwarding 127.0.0.1:{port} to Docker. Ctrl-C to revoke.', flush=True)
        await reader.read(1)
    finally:
        # Do not wait for open browser connections before cancelling relays.
        listener.close()
        writer.close()


def main():
    pane = os.environ['TMUX_PANE']
    server = subprocess.check_output(['/usr/bin/tmux', 'display-message', '-pt', pane, '#{socket_path}'],
                                     text=True, timeout=3).rstrip('\n')
    directory = endpoint(server, pane)
    value = input('Allow local clients to reach Docker on TCP port (1024-65535): ')
    if not re.fullmatch('[1-9][0-9]{3,4}', value) or not 1024 <= int(value) <= 65535:
        raise ValueError('Invalid port')
    if endpoint(server, pane) != directory:
        raise ValueError('Docker session changed')
    os.chdir(directory)  # Unix socket paths must fit in sun_path.
    asyncio.run(serve(int(value)))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        message = 'Check the Docker session and port'
        if isinstance(error, ValueError):
            message = str(error)
        elif isinstance(error, OSError) and error.errno == errno.EADDRINUSE:
            message = 'Address already in use'
        print(f'Docker forwarding failed: {message}', file=sys.stderr)
        subprocess.run(['/usr/bin/tmux', 'display-message', '-l', 'Docker forwarding failed: ' + message])
        sys.exit(1)
    except (EOFError, KeyboardInterrupt):
        pass
