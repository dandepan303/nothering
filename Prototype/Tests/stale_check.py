#!/usr/bin/env python3
"""What the link makes of an iPhone that is listed and doesn't answer, and of one that then
turns up afresh. Run by run.sh, which plays the listing (a service registered on a port nobody
listens on, as the system listed the iPhone's old listener after the wake of Dec 19) and then
starts the stand-in.

  stale_check.py listed LINK_PORT STATE_FILE LINK_LOG   the listing is there, and nothing behind it
  stale_check.py afresh LINK_PORT STATE_FILE LINK_LOG   the stand-in has just been started
  stale_check.py woke LINK_PORT STATE_FILE LINK_LOG LINK_PID
                                                        the Mac wakes, with the stand-in there
"""
import asyncio, json, os, signal, socket, struct, sys, time

PHASE, LINK, STATE, LOG = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
failures = []


def check(ok, what):
    print(("ok      " if ok else "FAILED  ") + what, flush=True)
    if not ok:
        failures.append(what)


def state():
    with open(STATE) as f:
        return json.load(f)


def said(words):
    with open(LOG) as f:
        return sum(words in line for line in f)


async def until(condition, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if condition(state()):
                return True
        except (OSError, ValueError, KeyError):
            pass
        await asyncio.sleep(0.2)
    return False


async def hello():
    """What the helper does every few seconds: a greeting through the link, which is answered
    only once the iPhone has answered the link."""
    try:
        reader, writer = await asyncio.open_connection("127.0.0.1", LINK)
        writer.write(b"\x05\x01\x00")
        try:
            return await asyncio.wait_for(reader.readexactly(2), 5) == b"\x05\x00"
        finally:
            writer.close()
    except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError):
        return False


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


async def listed():
    check(await until(lambda s: s["listed"], 10), "listed: the link sees the listing")
    check(not state()["inSight"], "listed: which alone doesn't put the iPhone in sight")
    # Nobody has asked for anything: the link asks the iPhone on its own account.
    check(await until(lambda s: s["unanswered"] >= 1, 8), f"listed: the link asks it by itself, and counts that it didn't answer ({state()})")
    check(not state()["inSight"] and state()["listed"], "listed: listed still, and not in sight")
    # The helper asks every few seconds while there is no network.
    started = time.monotonic()
    answered = False
    while time.monotonic() - started < 20 and said("looking for it afresh") == 0:
        answered = answered or await hello()
        await asyncio.sleep(0.5)
    check(not answered, "listed: a client's greeting is never answered")
    check(said("looking for it afresh") == 1, f"listed: after two connections that came to nothing the link looks for the iPhone afresh ({time.monotonic() - started:.1f}s)")
    check(await until(lambda s: s["listed"] and not s["inSight"] and s["unanswered"] >= 2, 5),
          f"listed: the system hands the same listing over again, and it still isn't in sight ({state()})")
    check(said("iPhone in sight") == 0, "listed: the link never said the iPhone was in sight")


async def afresh():
    # No client asks: the link sees the new listing and asks the iPhone itself.
    check(await until(lambda s: s["inSight"] and s["unanswered"] == 0, 12), f"afresh: an iPhone that turns up afresh is asked at once, answers, and is in sight ({state()})")
    check(said("iPhone in sight") == 1, "afresh: which the link says")

    async def echo(reader, writer):
        writer.write(b"echo " + await reader.readline())
        await writer.drain()
        writer.close()
    server = await asyncio.start_server(echo, "127.0.0.1", 0)
    try:
        check(await asyncio.wait_for(fetch(server.sockets[0].getsockname()[1], b"through"), 10), "afresh: and a session goes through")
    except Exception as error:
        check(False, f"afresh: and a session goes through ({error!r})")
    server.close()


async def woke():
    pid = int(sys.argv[5])
    # Let the link go unused, so that nothing but its own asking brings the iPhone back in sight.
    check(await until(lambda s: s["inSight"] and s["links"] == 0 and not s["watching"], 15), "woke: the link is idle, with the iPhone in sight")
    os.kill(pid, signal.SIGUSR1)
    check(await until(lambda s: not s["inSight"], 3) or said("the Mac woke: the iPhone counts as in sight again once it answers") == 1,
          "woke: after a wake the iPhone isn't in sight on the strength of the listing")
    # With someone at the Mac it is asked at once; in a wake with the screen dark, after 20 seconds.
    check(await until(lambda s: s["inSight"], 30), f"woke: the link asks it by itself, and it is in sight again once it answers ({state()})")
    check(said("the Mac woke: the iPhone counts as in sight again once it answers") == 1 and said("iPhone in sight") == 2,
          "woke: the link says both, in the log")


asyncio.run({"listed": listed, "afresh": afresh, "woke": woke}[PHASE]())
print(f"{PHASE}: ok" if not failures else f"{PHASE}: {len(failures)} failed")
sys.exit(1 if failures else 0)
