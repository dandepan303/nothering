#!/usr/bin/env python3
"""End-to-end checks for the Mac link tool, against the stand-in for the iPhone. Run by run.sh.

  link_test.py LINK_PORT STATE_FILE PHONE_PID [BURST] [MODE] [PHONE_STATUS_FILE] [KEY] [LINK_PID]

MODE says what the two ends are, and so what to expect of them:

  multiplexed      both multiplex: sessions are streams inside a few connections (the default)
  old-iphone       the stand-in answers as an iPhone from before multiplexing: a connection each
  no-multiplexing  the link is told not to multiplex: a connection each

KEY is the key the stand-in is expected to answer to: a pairing's ID, or "old" for the secret
from before pairing. LINK_PID is the link's process, which is told to act as it does when the
Mac wakes.

Everything stays on this Mac: the stand-in's proxy connects to servers this script runs.
"""
import asyncio, hashlib, json, os, resource, signal, socket, struct, sys, time

LINK, STATE, PHONE_PID = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
BURST = int(sys.argv[4]) if len(sys.argv) > 4 else 100
MODE = sys.argv[5] if len(sys.argv) > 5 else "multiplexed"
MULTIPLEXED = MODE == "multiplexed"
# What the stand-in's side counts (see FakePhone): what the iPhone app goes by.
PHONE_STATUS = sys.argv[6] if len(sys.argv) > 6 else None
KEY = sys.argv[7] if len(sys.argv) > 7 else None
LINK_PID = int(sys.argv[8]) if len(sys.argv) > 8 else None
LOOPBACK = socket.inet_aton("127.0.0.1")
failures = []
figures = {}

# A burst of a thousand is a thousand sockets here and a thousand more for the servers below.
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (min(10240, hard), hard))


def check(ok, what):
    print(("ok      " if ok else "FAILED  ") + what, flush=True)
    if not ok:
        failures.append(what)


def state():
    with open(STATE) as f:
        return json.load(f)


def quiet(s):
    """No session open. The link's own event stream is a stream too, while it is open."""
    return s["active"] == 0 and s["pending"] == 0 and s["streams"] == (1 if MULTIPLEXED and s["watching"] else 0)


def phone():
    with open(PHONE_STATUS) as f:
        return json.load(f)


async def until(condition, seconds, read=state):
    """Waits for something the link writes to its state file about once a second (or, with
    `read=phone`, the stand-in to its own)."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if condition(read()):
                return True
        except (OSError, ValueError):
            pass
        await asyncio.sleep(0.2)
    return False


async def presence(tcp_port):
    """The iPhone's app takes a Mac for gone when nothing new came from it for 15 seconds, and
    stops the proxy. It used to go by new connections; a multiplexed one stays open, so each
    stream has to count as a connection did. The helper's check every 9 seconds is such a stream."""
    # The bursts left connections that close once they have been idle for 3 seconds, which is
    # about when the count below was taken: they are waited out, so that it only changes if
    # the greeting changes it.
    if MULTIPLEXED:
        await until(lambda s: s["links"] <= 1, 8)
    await asyncio.wait_for(fetch(tcp_port, b"here"), 10)
    await asyncio.sleep(2.5)
    before = phone()
    links = state()["links"]
    reader, writer = await greet()  # what the helper's check does, and no more
    writer.close()
    # On this Mac the stand-in is reached over loopback, which it takes for the cable: a Mac on
    # the cable counts as a USB client, one on the radio by when it was last heard from.
    arrived = await until(lambda p: p["total"] == before["total"] + 1 and (p["usb"] == before["usb"] + 1 or 0 <= p["wirelessAgo"] < 2), 3, phone)
    if MULTIPLEXED:
        check(arrived and links >= 1 and state()["links"] == links,
              f"presence: a greeting alone, on a connection that was already open, counts the Mac as there ({phone()})")
    else:
        check(arrived, f"presence: a greeting alone counts the Mac as there ({phone()})")


async def woke(tcp_port):
    """The Mac wakes from a sleep long enough to have cost it every connection to the iPhone,
    which nothing here can bring about: a signal has the link do what it does then. It drops
    what it holds, and connects again without waiting for a client to ask."""
    async def hold(reader, writer):
        await reader.read()
        writer.close()
    server = await asyncio.start_server(hold, "127.0.0.1", 0)
    reader, writer = await connect(server.sockets[0].getsockname()[1])
    check(await until(lambda s: s["active"] == 1 and s["watching"], 3), "woke: a session is open, and the event stream")
    served = phone()["total"] if PHONE_STATUS else None
    os.kill(LINK_PID, signal.SIGUSR1)
    started = time.monotonic()
    try:
        closed = await asyncio.wait_for(reader.read(), 3) == b""
    except ConnectionError:
        closed = True
    except asyncio.TimeoutError:
        closed = False
    check(closed, f"woke: a session that was open across the sleep is closed at once ({time.monotonic() - started:.2f}s)")
    writer.close()
    server.close()
    if MULTIPLEXED:
        check(await until(lambda s: s["active"] == 0 and s["watching"] and s["links"] == 1 and s["streams"] == 1, 4),
              f"woke: the link has connected again by itself: one connection, carrying its event stream ({state()})")
    else:
        check(await until(lambda s: s["active"] == 0 and s["watching"], 4), f"woke: the link has opened its event stream again by itself ({state()})")
    if PHONE_STATUS:
        check(await until(lambda p: p["total"] > served, 3, phone), "woke: which the iPhone's side took as a new session, with no client asking")
    try:
        await asyncio.wait_for(fetch(tcp_port, b"awake"), 10)
        check(True, "woke: the next session goes through")
    except Exception as error:
        check(False, f"woke: the next session goes through ({error!r})")
    check(await until(lambda s: s["inSight"] and s["unanswered"] == 0, 3), f"woke: and the iPhone, having answered, is in sight again ({state()})")


async def greet():
    reader, writer = await asyncio.open_connection("127.0.0.1", LINK)
    writer.write(b"\x05\x01\x00")
    if await reader.readexactly(2) != b"\x05\x00":
        raise ConnectionError("greeting refused")
    return reader, writer


async def connect(port):
    reader, writer = await greet()
    writer.write(b"\x05\x01\x00\x01" + LOOPBACK + struct.pack(">H", port))
    reply = await reader.readexactly(10)
    if reply[1] != 0:
        writer.close()
        raise ConnectionError(f"request rejected, code {reply[1]}")
    return reader, writer


async def fetch(port, word):
    """One CONNECT through the link to the echo server. Returns how long the proxy took to answer."""
    started = time.monotonic()
    reader, writer = await connect(port)
    try:
        took = time.monotonic() - started
        writer.write(word + b"\n")
        if await reader.readline() != b"echo " + word + b"\n":
            raise ConnectionError("wrong answer")
        return took
    finally:
        writer.close()


async def burst(ports, count, label, figure=None):
    """`count` connections at once, to the echo servers in turn: a browser's burst goes to many
    hosts, and one server here couldn't take them all in the same instant (see `main`)."""
    ports = ports if isinstance(ports, list) else [ports]
    started = time.monotonic()
    results = await asyncio.gather(*(asyncio.wait_for(fetch(ports[i % len(ports)], b"w%d" % i), 30) for i in range(count)), return_exceptions=True)
    elapsed = time.monotonic() - started
    took = sorted(r for r in results if isinstance(r, float))
    errors = [r for r in results if not isinstance(r, float)]
    line = f"{label}: {len(took)} of {count} connections"
    if took:
        line += f" in {elapsed:.2f}s (median {took[len(took) // 2] * 1000:.0f} ms, slowest {took[-1] * 1000:.0f} ms)"
    if errors:
        line += f"; first error: {errors[0]!r}"
    check(not errors, line)
    if figure and not errors:
        figures[figure] = f"{elapsed:.2f}"


async def datagrams(port, count):
    """UDP ASSOCIATE, datagrams of several sizes to the echo server, and their answers."""
    reader, writer = await greet()
    try:
        writer.write(b"\x05\x03\x00\x01" + bytes(6))
        reply = await reader.readexactly(10)
        if reply[1] != 0:
            raise ConnectionError(f"association rejected, code {reply[1]}")
        relay = ("127.0.0.1", struct.unpack(">H", reply[8:10])[0])
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setblocking(False)
        header = b"\x00\x00\x00\x01" + LOOPBACK + struct.pack(">H", port)
        answered = 0
        for index in range(count):
            payload = b"ping %d " % index + bytes([index % 251]) * (index * 37 % 1200)
            sock.sendto(header + payload, relay)
            answer = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(sock, 4096), 5)
            answered += answer == header + b"echo " + payload
        sock.close()
        return answered
    finally:
        writer.close()


async def ends(tcp_port):
    """What happens at the end of a stream."""
    # The far server answers and closes: the client must see the end without closing anything itself.
    reader, writer = await connect(tcp_port)
    writer.write(b"bye\n")
    line = await reader.readline()
    try:
        rest = await asyncio.wait_for(reader.read(), 4)
        check(line == b"echo bye\n" and rest == b"", "ends: when the far server closes, the client gets everything and then the end")
    except asyncio.TimeoutError:
        check(False, "ends: when the far server closes, the client sees the end")
    writer.close()

    # The client finishes sending and the far server says nothing more: the session must not stay open.
    async def silent(reader, writer):
        await reader.read()
        writer.close()
    server = await asyncio.start_server(silent, "127.0.0.1", 0)
    reader, writer = await connect(server.sockets[0].getsockname()[1])
    writer.write(b"done")
    writer.write_eof()
    started = time.monotonic()
    try:
        await asyncio.wait_for(reader.read(), 9)
        check(True, f"ends: a client that finished sending is let go once the far side is done ({time.monotonic() - started:.1f}s)")
    except asyncio.TimeoutError:
        check(False, "ends: a client that finished sending is let go once the far side is done")
    writer.close()
    server.close()

    # The client finishes sending, and only then does the far server answer. A stream carries the
    # client's end to the far server; a connection of its own can't (TLS doesn't end one way), so
    # there the server never learns the client has finished, and the session is let go.
    async def late(reader, writer):
        heard = await reader.read()
        writer.write(b"heard %d bytes" % len(heard))
        await writer.drain()
        writer.close()
    server = await asyncio.start_server(late, "127.0.0.1", 0)
    reader, writer = await connect(server.sockets[0].getsockname()[1])
    writer.write(b"question")
    writer.write_eof()
    try:
        answer = await asyncio.wait_for(reader.read(), 9)
    except asyncio.TimeoutError:
        answer = None
    if MULTIPLEXED:
        check(answer == b"heard 8 bytes", f"ends: a client that ends first still gets its answer ({answer!r})")
    else:
        check(answer == b"", "ends: without multiplexing, a client that ends first is let go, unanswered")
    writer.close()
    server.close()


def pattern(size, seed):
    block = hashlib.sha256(b"%d" % seed).digest() * 4096
    return (block * (size // len(block) + 1))[:size]


async def large(echo_ports):
    """More than a window each way, a reader that stalls, and other sessions meanwhile."""
    size = 8 * 1024 * 1024

    async def firehose(reader, writer):
        await reader.readline()
        writer.write(pattern(size, 1))
        await writer.drain()
        writer.close()

    async def sink(reader, writer):
        length = struct.unpack(">Q", await reader.readexactly(8))[0]
        digest = hashlib.sha256(await reader.readexactly(length)).hexdigest()
        writer.write(digest.encode() + b"\n")
        await writer.drain()
        writer.close()

    down = await asyncio.start_server(firehose, "127.0.0.1", 0)
    up = await asyncio.start_server(sink, "127.0.0.1", 0)

    # A download nobody reads for a while: it has to wait without holding up anyone else.
    reader, writer = await connect(down.sockets[0].getsockname()[1])
    writer.write(b"go\n")
    await asyncio.sleep(1)
    await burst(echo_ports, 50, "while a large download sits unread")
    started = time.monotonic()
    data = await asyncio.wait_for(reader.read(), 30)
    check(data == pattern(size, 1), f"large: 8 MB down arrives whole after stalling ({len(data)} bytes in {time.monotonic() - started:.2f}s)")
    writer.close()

    # Uploads and downloads side by side.
    async def upload(seed):
        reader, writer = await connect(up.sockets[0].getsockname()[1])
        body = pattern(size // 2, seed)
        writer.write(struct.pack(">Q", len(body)) + body)
        answer = await reader.readline()
        writer.close()
        return answer.decode().strip() == hashlib.sha256(body).hexdigest()

    async def download():
        reader, writer = await connect(down.sockets[0].getsockname()[1])
        writer.write(b"go\n")
        data = await reader.read()
        writer.close()
        return data == pattern(size, 1)

    started = time.monotonic()
    results = await asyncio.gather(*(asyncio.wait_for(upload(seed), 60) for seed in range(4)),
                                   *(asyncio.wait_for(download(), 60) for _ in range(4)), return_exceptions=True)
    megabytes = (4 * size // 2 + 4 * size) / 1e6
    check(all(r is True for r in results), f"large: 4 uploads and 4 downloads at once arrive whole ({megabytes:.0f} MB in {time.monotonic() - started:.2f}s; {results})")
    down.close()
    up.close()


async def dropped(tcp_port):
    """Every multiplexed connection is cut while a burst is on it, as when the radio drops out."""
    async def slow(reader, writer):
        line = await reader.readline()
        await asyncio.sleep(0.6)
        writer.write(b"echo " + line)
        await writer.drain()
        writer.close()
    servers = [await asyncio.start_server(slow, "127.0.0.1", 0, backlog=128) for _ in range(8)]
    ports = [server.sockets[0].getsockname()[1] for server in servers]
    count = 200
    started = time.monotonic()
    tasks = [asyncio.ensure_future(asyncio.wait_for(fetch(ports[i % len(ports)], b"d%d" % i), 15)) for i in range(count)]
    await asyncio.sleep(0.3)
    os.kill(PHONE_PID, signal.SIGHUP)
    results = await asyncio.gather(*tasks, return_exceptions=True)
    elapsed = time.monotonic() - started
    cut = sum(not isinstance(r, float) for r in results)
    check(cut > 0 and elapsed < 5, f"dropped: {cut} of {count} sessions on the cut connections are closed at once, none left hanging ({elapsed:.2f}s)")
    await burst(ports, count, "dropped: the same burst again goes through on new connections")
    check(await until(lambda s: s["multiplexed"] and quiet(s), 8), "dropped: the link is multiplexed still, with nothing left open")
    for server in servers:
        server.close()


async def silent(tcp_port):
    """The stand-in stops answering without closing anything, as an iPhone out of range does."""
    await asyncio.wait_for(fetch(tcp_port, b"before"), 10)
    os.kill(PHONE_PID, signal.SIGSTOP)
    started = time.monotonic()
    try:
        await asyncio.wait_for(fetch(tcp_port, b"unheard"), 15)
        check(False, "silent: a session isn't answered by an iPhone that went quiet")
    except Exception:
        check(9 < time.monotonic() - started < 13, f"silent: a session unanswered for 10 seconds is closed ({time.monotonic() - started:.1f}s)")
    check(await until(lambda s: s["links"] == 0, 3), "silent: and every connection that was as quiet is dropped, not waited on")
    os.kill(PHONE_PID, signal.SIGCONT)
    try:
        await asyncio.wait_for(fetch(tcp_port, b"after"), 10)
        check(True, "silent: once the iPhone answers again, a new connection carries the next session")
    except Exception as error:
        check(False, f"silent: once the iPhone answers again, a new connection carries the next session ({error!r})")
    check(await until(lambda s: s["inSight"] and s["unanswered"] == 0, 3), f"silent: and it is in sight, with nothing held against it ({state()})")


class EchoDatagrams(asyncio.DatagramProtocol):
    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, address):
        self.transport.sendto(b"echo " + data, address)


async def main():
    async def echo(reader, writer):
        line = await reader.readline()
        writer.write(b"echo " + line)
        await writer.drain()
        writer.close()

    # The system queues at most 128 connections that a server hasn't accepted yet, and makes the
    # rest try again a second later. With multiplexing a burst reaches the far servers all in
    # the same instant, so it is spread over several, as a real one is over many hosts.
    servers = [await asyncio.start_server(echo, "127.0.0.1", 0, backlog=128) for _ in range(16)]
    echo_ports = [server.sockets[0].getsockname()[1] for server in servers]
    tcp_port = echo_ports[0]
    transport, _ = await asyncio.get_running_loop().create_datagram_endpoint(EchoDatagrams, local_addr=("127.0.0.1", 0))
    udp_port = transport.get_extra_info("sockname")[1]

    # The most connections and streams the link reports while the checks run.
    most = {"links": 0, "streams": 0}

    async def watch():
        while True:
            try:
                now = state()
                most["links"] = max(most["links"], now.get("links", 0))
                most["streams"] = max(most["streams"], now.get("streams", 0))
            except (OSError, ValueError):
                pass
            await asyncio.sleep(0.1)
    watcher = asyncio.ensure_future(watch())

    print(f"-- {MODE}")
    check(await until(lambda s: s["inSight"], 20), "the link finds the stand-in iPhone")
    try:
        await asyncio.wait_for(fetch(tcp_port, b"first"), 15)
        check(True, "TCP: a CONNECT goes through and the bytes come back")
    except Exception as error:
        check(False, f"TCP: a CONNECT goes through ({error!r})")
    check(await until(lambda s: s["multiplexed"] == MULTIPLEXED, 3), f"state: the link says it is {'multiplexed' if MULTIPLEXED else 'not multiplexed'}")
    if KEY:
        check(await until(lambda s: s["key"] == KEY, 3), f"state: the iPhone answered to the key expected, {KEY} ({state()['key']})")
    try:
        answered = await datagrams(udp_port, 40)
        check(answered == 40, f"UDP: datagrams go out as frames and their answers come back as datagrams ({answered} of 40)")
    except Exception as error:
        check(False, f"UDP: datagrams go through ({error!r})")

    await ends(tcp_port)
    await burst(echo_ports, BURST, "burst", f"burst of {BURST}")
    check(await until(lambda s: s["watching"], 3), "state: the event stream is open while the link is in use")
    check(await until(quiet, 8), "state: no session stays open once its connection has ended")
    check(await until(lambda s: time.time() - s["answered"] < 8 and s["pending"] == 0, 5), "state: the iPhone was heard from, and nothing is left pending")
    await large(echo_ports)

    # Well past what a browser opens at once, and past the 150 that used to queue for seconds.
    # Without multiplexing every session is a connection to the stand-in's listener, which takes
    # no more than its queue holds in one instant either: 150 is as far as that goes.
    for count in (150, 500, 1000) if MULTIPLEXED else (150,):
        await burst(echo_ports, count, f"burst of {count}", f"burst of {count}")
    check(await until(quiet, 10), "state: nothing is left open after the bursts")
    # What tells afterwards how full the link got, and whether its local port kept taking clients.
    now = state()
    check(now["peak"] >= 100 and 0 <= time.time() - now["peakAt"] < 300, f"state: the most sessions open at once are kept, and when ({now['peak']})")
    check(0 <= time.time() - now["accepted"] < 60 and now["acceptFailures"] == 0 and now["acceptError"] == 0,
          f"state: when a client was last taken off the local port, and that none was dropped ({now['acceptFailures']})")
    check(now["fileLimit"] >= 4096, f"state: how many files the link may hold open ({now['fileLimit']})")
    if PHONE_STATUS:
        # The link's own event stream is a session on the stand-in's side for as long as it is open.
        check(await until(lambda p: p["active"] <= 1, 10, phone), f"state: nothing is left open on the iPhone's side either ({phone()})")
        await presence(tcp_port)
    if LINK_PID:
        await woke(tcp_port)
    if MULTIPLEXED:
        check(1 < most["links"] <= 4, f"state: the bursts were spread over more than one connection, and no more than 4 ({most['links']})")
        check(most["streams"] > 100, f"state: hundreds of streams were open at once ({most['streams']})")
        # An unused link holds no connection: the event stream is let go a while after the last
        # client, and a connection a while after its last stream (3 seconds each here, where an
        # installed link waits 30 and 10).
        check(await until(lambda s: s["links"] == 0 and not s["watching"], 12), "state: an unused link lets go of its event stream and its connections")
        await burst(echo_ports, 20, "after the connections were closed for being idle")
        await dropped(tcp_port)
        await silent(tcp_port)
    else:
        check(most["links"] == 0 and most["streams"] == 0, "state: no connection was shared")

    # The stand-in's listener restarts on a new port, as an iPhone's does when iOS takes it down.
    # The address the link remembered is now wrong, and connections have to fall back to the service.
    os.kill(PHONE_PID, signal.SIGUSR2)
    await asyncio.sleep(2.5)
    await burst(echo_ports, 20, "after the iPhone's listener restarts")
    await burst(echo_ports, BURST, "burst again")

    # The proxy is switched off on the stand-in: the link hears it on the event stream, and so
    # does a client that asked for the event stream itself (command 0x84), through the link.
    check(await until(lambda s: s["watching"], 8), "state: the event stream is open again after the restart")
    reader, writer = await greet()
    writer.write(b"\x05\x84\x00\x01" + bytes(6))
    check((await reader.readexactly(10))[1] == 0, "events: a client's own event stream is accepted through the link")
    check(state()["watching"], "state: the link's own event stream is open as the proxy is about to stop")
    os.kill(PHONE_PID, signal.SIGUSR1)
    try:
        check(await asyncio.wait_for(reader.read(1), 4) == b"\x01", "events: 'stopped' arrives on it as the proxy stops")
    except asyncio.TimeoutError:
        check(False, "events: 'stopped' arrives on a client's event stream as the proxy stops")
    writer.close()
    check(await until(lambda s: s["answered"] == 0, 4), "state: the link knows at once that the proxy was stopped")
    try:
        await asyncio.wait_for(fetch(tcp_port, b"late"), 12)
        check(False, "a connection after the proxy stopped is refused")
    except Exception:
        check(True, "a connection after the proxy stopped is refused")
    check(await until(lambda s: s["links"] == 0 and s["active"] == 0, 12), "state: nothing is left open to a proxy that stopped")

    watcher.cancel()
    print("figures (%s): %s" % (MODE, ", ".join(f"{k} {v}s" for k, v in figures.items())))
    print("link: ok" if not failures else f"link: {len(failures)} failed")
    sys.exit(1 if failures else 0)


asyncio.run(main())
