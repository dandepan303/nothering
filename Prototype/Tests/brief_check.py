#!/usr/bin/env python3
"""Whether the link reaches the stand-in right now, and how. Run by run.sh between changes to
the stand-in, with the link left running.

  brief_check.py LINK_PORT STATE_FILE KEY MULTIPLEXED

KEY is the key the iPhone is expected to answer to (a pairing's ID, or "old"), MULTIPLEXED 1 or 0.
"""
import asyncio, json, socket, struct, sys, time

LINK, STATE, KEY, MULTIPLEXED = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4] == "1"
failures = []


def check(ok, what):
    print(("ok      " if ok else "FAILED  ") + what, flush=True)
    if not ok:
        failures.append(what)


def state():
    with open(STATE) as f:
        return json.load(f)


async def fetch(port, word):
    reader, writer = await asyncio.open_connection("127.0.0.1", LINK)
    try:
        writer.write(b"\x05\x01\x00")
        if await reader.readexactly(2) != b"\x05\x00":
            raise ConnectionError("greeting refused")
        writer.write(b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack(">H", port))
        if (await reader.readexactly(10))[1] != 0:
            raise ConnectionError("request rejected")
        writer.write(word + b"\n")
        return await reader.readline() == b"echo " + word + b"\n"
    finally:
        writer.close()


async def main():
    async def echo(reader, writer):
        writer.write(b"echo " + await reader.readline())
        await writer.drain()
        writer.close()
    server = await asyncio.start_server(echo, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]

    # The link finds the stand-in again by itself, and may first try the key the last one took.
    started = time.monotonic()
    through = False
    while not through and time.monotonic() - started < 30:
        try:
            through = await asyncio.wait_for(fetch(port, b"hello"), 12)
        except Exception:
            await asyncio.sleep(0.5)
    how = "multiplexed" if MULTIPLEXED else "a connection each"
    check(through, f"a session gets through ({time.monotonic() - started:.1f}s after the stand-in changed)")
    await asyncio.sleep(1.2)
    now = state()
    check(now["key"] == KEY, f"with the key expected: {KEY} ({now['key']})")
    check(now["multiplexed"] == MULTIPLEXED, f"and {how}")
    results = await asyncio.gather(*(asyncio.wait_for(fetch(port, b"w%d" % i), 15) for i in range(40)), return_exceptions=True)
    check(all(r is True for r in results), f"40 at once get through as well ({sum(r is True for r in results)})")
    sys.exit(1 if failures else 0)


asyncio.run(main())
