"""Host-side trial of explicit, revocable forwards to two private QEMU sockets."""
import asyncio
import errno
import sys
from contextlib import asynccontextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin/.local/lib/sandbox'))
from forward import relay

LOOPBACK = '127.0.0.1'


@asynccontextmanager
async def grant(endpoint, port=0):
    """The host chooses both ends. Never take a destination from a client."""
    active = set()

    async def connect(reader, writer):
        try:
            guest = await asyncio.wait_for(asyncio.open_unix_connection(endpoint), 2)
            await relay((reader, writer), guest)
        except OSError:
            pass
        finally:
            writer.close()

    def accept(reader, writer):
        if len(active) >= 64:
            writer.close()
            return
        task = asyncio.create_task(connect(reader, writer))
        active.add(task)
        task.add_done_callback(active.discard)

    server = await asyncio.start_server(accept, LOOPBACK, port)
    try:
        listener, = server.sockets
        address, assigned = listener.getsockname()
        assert address == LOOPBACK
        yield assigned
    finally:
        server.close()
        for task in active:
            task.cancel()
        await asyncio.gather(*active, return_exceptions=True)
        await server.wait_closed()


async def check(port, marker):
    reader, writer = await asyncio.open_connection(LOOPBACK, port)
    try:
        writer.write(b'GET / HTTP/1.0\r\nHost: localhost\r\n\r\n')
        await writer.drain()
        headers = await reader.readuntil(b'\r\n\r\n')
        assert b' 200 ' in headers.splitlines()[0]
        assert await reader.readline() == marker + b'\n'
    finally:
        writer.close()
        await writer.wait_closed()


async def main():
    alpha, beta = [Path(f'ports-{name}/app.sock') for name in ('alpha', 'beta')]
    for endpoint in (alpha, beta):
        assert endpoint.is_socket() and list(endpoint.parent.iterdir()) == [endpoint]

    async with grant(beta) as other:
        async with grant(alpha) as port:
            try:
                async with grant(beta, port):
                    raise AssertionError('collision unexpectedly accepted')
            except OSError as exc:
                assert exc.errno == errno.EADDRINUSE
            await asyncio.gather(check(port, b'alpha'), check(other, b'beta'))
            # Hold an incomplete HTTP request across revocation.
            reader, writer = await asyncio.open_connection(LOOPBACK, port)
            writer.write(b'GET / HTTP/1.0\r\n')
            await writer.drain()
            await check(port, b'alpha')
            assert not reader.at_eof()
        assert await reader.read() == b''
        writer.close()
        await writer.wait_closed()
        try:
            await asyncio.open_connection(LOOPBACK, port)
        except ConnectionRefusedError:
            pass
        else:
            raise AssertionError('revoked port is still listening')
        await check(other, b'beta')
        async with grant(beta, port) as reused:
            await check(reused, b'beta')
    print('Loopback forwarding, collision, active revocation and reuse passed.')


if __name__ == '__main__':
    asyncio.run(asyncio.wait_for(main(), 15))
