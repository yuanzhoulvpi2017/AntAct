"""Chrome native messaging <-> single local AntAct client. No TCP listener."""

import asyncio
import fcntl
import os
from pathlib import Path
import struct
import sys

ORIGIN = "chrome-extension://nkhehejkabfdgfgdejgigbkdepilmpjl/"
NAME = "com.antact.voice"
LIMIT = 512_000


async def relay(root):
    path = root / "voice.sock"
    # Chrome starts one host per port. Never replace a live session.
    lock = (root / "voice.lock").open("a")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    path.unlink(missing_ok=True)
    peer = None
    finished = asyncio.Event()

    def send(data):
        sys.stdout.buffer.write(struct.pack("=I", len(data)) + data)
        sys.stdout.buffer.flush()

    async def client(reader, writer):
        nonlocal peer
        if peer is not None:
            writer.close()
            return
        peer = writer
        try:
            while line := await reader.readline():
                if len(line) > LIMIT:
                    break
                send(line.rstrip(b"\n"))
        finally:
            writer.close()
            finished.set()

    async def chrome():
        reader = asyncio.StreamReader(limit=LIMIT)
        transport, _ = await asyncio.get_running_loop().connect_read_pipe(
            lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer
        )
        try:
            while True:
                (n,) = struct.unpack("=I", await reader.readexactly(4))
                if n > LIMIT:
                    break
                data = await reader.readexactly(n)
                if peer and b"\n" not in data:
                    peer.write(data + b"\n")
                    await peer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            transport.close()
            finished.set()

    server = await asyncio.start_unix_server(client, path=path, limit=LIMIT)
    async with server:
        task = asyncio.create_task(chrome())
        try:
            send(b'{"ready":true}')
            await finished.wait()
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            if peer:
                peer.close()
            path.unlink(missing_ok=True)
            lock.close()


if __name__ == "__main__":
    if sys.argv[1:2] != [ORIGIN]:
        sys.exit(1)
    os.umask(0o077)
    asyncio.run(relay(Path(__file__).resolve().parent))
