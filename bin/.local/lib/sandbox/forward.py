"""Fixed loopback TCP port on each side of a per-launch Unix socket.

Host accepts TCP clients, never destinations from the sandbox. Only bytes cross
this bridge: no host socket descriptors or ambient network access are passed.
"""
import asyncio
import os
import signal
import socket
import sys
import tempfile


async def copy(reader, writer):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
    writer.write_eof()


async def relay(left, right):
    try:
        await asyncio.gather(copy(left[0], right[1]), copy(right[0], left[1]))
    except OSError:
        pass
    finally:
        left[1].close()
        right[1].close()


async def host(tcp, unix, lifetime):
    pending = asyncio.Queue(maxsize=4)
    slots = asyncio.Semaphore(64)

    def ready(reader, writer):
        if pending.full():
            writer.close()
        else:
            pending.put_nowait((reader, writer))

    async def client(reader, writer):
        if slots.locked():
            writer.close()
            return
        async with slots:
            try:
                guest = await asyncio.wait_for(pending.get(), 2)
                guest[1].write(b'1')
                await relay((reader, writer), guest)
            except (OSError, TimeoutError):
                writer.close()

    done = asyncio.Event()
    loop = asyncio.get_running_loop()
    loop.add_reader(lifetime, done.set)
    # Let start_host's finally remove the socket on an explicit helper stop.
    loop.add_signal_handler(signal.SIGTERM, done.set)
    # Do not wait for a browser keepalive or the preconnected guest channel.
    # The process exits immediately when its owning Bubblewrap process dies.
    bridge = await asyncio.start_unix_server(ready, sock=unix)
    listener = await asyncio.start_server(client, sock=tcp)
    await done.wait()
    loop.remove_reader(lifetime)
    listener.close()
    bridge.close()


def start_host(port):
    directory = tempfile.mkdtemp(prefix='zipline-port.', dir=os.environ['XDG_RUNTIME_DIR'])
    path = directory + '/bridge'
    try:
        tcp = socket.socket()
        tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tcp.bind(('127.0.0.1', port))
        tcp.listen()
        unix = socket.socket(socket.AF_UNIX)
        unix.bind(path)
        unix.listen()
        lifetime = os.pidfd_open(os.getpid())
        if os.fork():
            os.close(lifetime)
            return path
    except BaseException:
        if os.path.exists(path):
            os.unlink(path)
        os.rmdir(directory)
        raise
    # Do not retain the agent's terminal, setup descriptors or notification pipe.
    try:
        os.setsid()
        for fd in map(int, os.listdir('/proc/self/fd')):
            if fd not in (tcp.fileno(), unix.fileno(), lifetime):
                try:
                    os.close(fd)
                except OSError:
                    pass
        asyncio.run(host(tcp, unix, lifetime))
    finally:
        if os.path.exists(path):
            os.unlink(path)
        os.rmdir(directory)
        os._exit(0)


async def guest(port):
    active = set()

    async def connect(channel):
        try:
            server = await asyncio.open_connection('127.0.0.1', port)
        except OSError:
            channel[1].close()
            return
        await relay(channel, server)

    while True:
        channel = await asyncio.open_unix_connection('/run/agent/forward')
        if await channel[0].read(1) != b'1':
            return
        task = asyncio.create_task(connect(channel))
        active.add(task)
        task.add_done_callback(active.discard)


async def docker_bridge():
    # Runs inside the engine namespaces. Each stream starts with a two-byte
    # destination port. Zero reserves a lifetime connection for the host.
    async def connect(reader, writer):
        try:
            port = int.from_bytes(await asyncio.wait_for(reader.readexactly(2), 5), 'big')
            if port == 0:
                writer.write(b'1')
                await reader.read(1)
            elif port >= 1024:
                target = await asyncio.wait_for(asyncio.open_connection('127.0.0.1', port), 5)
                await relay((reader, writer), target)
        except (OSError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()

    server = await asyncio.start_unix_server(connect, sock=socket.socket(fileno=0))
    await server.serve_forever()


if __name__ == '__main__' and sys.argv[1:] == ['--docker']:
    asyncio.run(docker_bridge())
elif __name__ == '__main__':
    # Reparent to the sandbox init so interactive script(1) can exit normally.
    child = os.fork()
    if child:
        if os.waitpid(child, 0)[1]:
            sys.exit(1)
        os.execvp(sys.argv[2], sys.argv[2:])
    if os.fork():
        os._exit(0)
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    asyncio.run(guest(int(sys.argv[1])))
