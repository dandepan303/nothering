#!/usr/bin/env python3
"""End-to-end checks for the Mac link tool, against the stand-in for the iPhone. Run by run.sh.

  link_test.py LINK_PORT STATE_FILE PHONE_PID [BURST]

Everything stays on this Mac: the stand-in's proxy connects to servers this script runs.
"""
import asyncio, json, os, signal, socket, struct, sys, time

LINK, STATE, PHONE_PID = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
# More than the listen queue holds (128) at the same instant is refused by the system before the
# link sees it, as it would be for any local server, so the default stays under that.
BURST = int(sys.argv[4]) if len(sys.argv) > 4 else 100
LOOPBACK = socket.inet_aton("127.0.0.1")
failures = []


def check(ok, what):
    print(("ok      " if ok else "FAILED  ") + what, flush=True)
    if not ok:
        failures.append(what)


def state():
    with open(STATE) as f:
        return json.load(f)


async def until(condition, seconds):
    """Waits for something the link writes to its state file about once a second."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if condition(state()):
                return True
        except (OSError, ValueError):
            pass
        await asyncio.sleep(0.2)
    return False


async def greet():
    reader, writer = await asyncio.open_connection("127.0.0.1", LINK)
    writer.write(b"\x05\x01\x00")
    if await reader.readexactly(2) != b"\x05\x00":
        raise ConnectionError("greeting refused")
    return reader, writer


async def fetch(port, word):
    """One CONNECT through the link to the echo server. Returns how long the proxy took to answer."""
    started = time.monotonic()
    reader, writer = await greet()
    try:
        writer.write(b"\x05\x01\x00\x01" + LOOPBACK + struct.pack(">H", port))
        reply = await reader.readexactly(10)
        if reply[1] != 0:
            raise ConnectionError(f"request rejected, code {reply[1]}")
        took = time.monotonic() - started
        writer.write(word + b"\n")
        if await reader.readline() != b"echo " + word + b"\n":
            raise ConnectionError("wrong answer")
        return took
    finally:
        writer.close()


async def burst(port, count, label):
    started = time.monotonic()
    results = await asyncio.gather(*(asyncio.wait_for(fetch(port, b"w%d" % i), 20) for i in range(count)), return_exceptions=True)
    took = sorted(r for r in results if isinstance(r, float))
    errors = [r for r in results if not isinstance(r, float)]
    line = f"{label}: {len(took)} of {count} connections"
    if took:
        line += f" in {time.monotonic() - started:.2f}s (median {took[len(took) // 2] * 1000:.0f} ms, slowest {took[-1] * 1000:.0f} ms)"
    if errors:
        line += f"; first error: {errors[0]!r}"
    check(not errors, line)


async def datagram(port):
    """UDP ASSOCIATE, one datagram to the echo server, and its answer."""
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
        sock.sendto(header + b"ping", relay)
        answer = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(sock, 2048), 5)
        sock.close()
        return answer == header + b"echo ping"
    finally:
        writer.close()


async def connect(port):
    reader, writer = await greet()
    writer.write(b"\x05\x01\x00\x01" + LOOPBACK + struct.pack(">H", port))
    if (await reader.readexactly(10))[1] != 0:
        raise ConnectionError("request rejected")
    return reader, writer


async def ends(tcp_port):
    """What happens at the end of a stream, which the TLS between the Mac and the iPhone can't carry."""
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
    try:
        await asyncio.wait_for(reader.read(), 9)
        check(True, "ends: a client that finished sending is let go once the far side is quiet")
    except asyncio.TimeoutError:
        check(False, "ends: a client that finished sending is let go once the far side is quiet")
    writer.close()
    server.close()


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

    server = await asyncio.start_server(echo, "127.0.0.1", 0, backlog=1024)
    tcp_port = server.sockets[0].getsockname()[1]
    transport, _ = await asyncio.get_running_loop().create_datagram_endpoint(EchoDatagrams, local_addr=("127.0.0.1", 0))
    udp_port = transport.get_extra_info("sockname")[1]

    check(await until(lambda s: s["inSight"], 20), "the link finds the stand-in iPhone")
    try:
        await asyncio.wait_for(fetch(tcp_port, b"first"), 15)
        check(True, "TCP: a CONNECT goes through and the bytes come back")
    except Exception as error:
        check(False, f"TCP: a CONNECT goes through ({error!r})")
    try:
        check(await datagram(udp_port), "UDP: a datagram goes out as a frame and its answer comes back as a datagram")
    except Exception as error:
        check(False, f"UDP: a datagram goes through ({error!r})")

    await ends(tcp_port)
    await burst(tcp_port, BURST, "burst")
    check(await until(lambda s: s["active"] == 0, 8), "state: no session stays open once its connection has ended")
    check(await until(lambda s: time.time() - s["answered"] < 5 and s["pending"] == 0, 5), "state: the iPhone was heard from, and nothing is left pending")
    check(await until(lambda s: s["watching"], 8), "state: the event stream is open")

    # The stand-in's listener restarts on a new port, as an iPhone's does when iOS takes it down.
    # The address the link remembered is now wrong, and connections have to fall back to the service.
    os.kill(PHONE_PID, signal.SIGUSR2)
    await asyncio.sleep(2.5)
    await burst(tcp_port, 20, "after the iPhone's listener restarts")
    await burst(tcp_port, BURST, "burst again")

    # The proxy is switched off on the stand-in: the link hears it on the event stream.
    print("        (event stream open right after the restart and bursts: %s)" % state()["watching"])
    check(await until(lambda s: s["watching"], 8), "state: the event stream is open again after the restart")
    os.kill(PHONE_PID, signal.SIGUSR1)
    check(await until(lambda s: s["answered"] == 0, 4), "state: the link knows at once that the proxy was stopped")
    try:
        await asyncio.wait_for(fetch(tcp_port, b"late"), 12)
        check(False, "a connection after the proxy stopped is refused")
    except Exception:
        check(True, "a connection after the proxy stopped is refused")

    print("link: ok" if not failures else f"link: {len(failures)} failed")
    sys.exit(1 if failures else 0)


asyncio.run(main())
