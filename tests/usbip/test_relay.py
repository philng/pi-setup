#!/usr/bin/env python3
"""Exercise ansible/roles/usbip/files/usbip-relay against a fake usbipd.

A fake client imports a device and sends a mix of URBs; the fake usbipd
records the bytes it gets. Only URB_SHORT_NOT_OK on EP0 IN may change.
"""
import sys

sys.dont_write_bytecode = True
import importlib.machinery
import importlib.util
import pathlib
import socket
import struct
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
loader = importlib.machinery.SourceFileLoader("usbip_relay", str(ROOT / "ansible/roles/usbip/files/usbip-relay"))
spec = importlib.util.spec_from_loader("usbip_relay", loader)
relay = importlib.util.module_from_spec(spec)
loader.exec_module(relay)


def submit(seq, direction, ep, flags, length=0, packets=0, data=b"", iso=b""):
    return (
        struct.pack(">IIIIIIIIiI8s", 1, seq, 0x10002, direction, ep, flags, length, 0, packets, 0, b"\x80\x06\0\1\0\0\x40\0")
        + data
        + iso
    )


def unlink(seq, victim):
    return struct.pack(">IIIII", 2, seq, 0x10002, 0, 0) + struct.pack(">I", victim) + bytes(24)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def recv_all(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        assert chunk, f"connection closed after {len(buf)} of {n} bytes"
        buf += chunk
    return buf


def main():
    # Pure functions first.
    h = submit(1, 1, 0, 0x201)
    assert struct.unpack_from(">I", relay.fix_submit(h), 20)[0] == 0x200
    for keep in (submit(2, 1, 1, 0x201), submit(3, 0, 0, 0x201), submit(4, 1, 0, 0x200)):
        assert relay.fix_submit(keep) == keep
    assert relay.submit_payload(submit(5, 0, 2, 0, length=7)) == 7
    assert relay.submit_payload(submit(6, 1, 2, 0, length=64)) == 0
    assert relay.submit_payload(submit(7, 1, 3, 0, length=64, packets=2)) == 32
    assert relay.submit_payload(submit(8, 0, 3, 0, length=10, packets=2)) == 42
    assert relay.submit_payload(struct.pack(">IIIIIIIIi", 1, 9, 0, 1, 2, 0, 8, 0, -1) + bytes(12)) == 0

    backend_port, listen_port = free_port(), free_port()
    backend = socket.create_server(("127.0.0.1", backend_port))
    got = {}

    def fake_usbipd():
        conn, _ = backend.accept()
        with conn:
            req = recv_all(conn, 40)
            conn.sendall(struct.pack(">HHI", 0x111, 0x0003, 0) + bytes(312))
            got["req"] = req
            got["urbs"] = recv_all(conn, len(expected))
            conn.sendall(b"reply-from-device")

    threading.Thread(target=lambda: relay.asyncio.run(relay.main(listen_port, backend_port)), daemon=True).start()
    threading.Thread(target=fake_usbipd, daemon=True).start()

    req = struct.pack(">HHI", 0x111, 0x8003, 0) + b"1-1.3".ljust(32, b"\0")
    urbs = [
        submit(1, 1, 0, 0x201, length=64),  # EP0 IN GET_REPORT: flag must go
        submit(2, 0, 0, 0x001, length=3, data=b"abc"),  # EP0 OUT with data: untouched
        submit(3, 1, 1, 0x001, length=64),  # interrupt IN: untouched
        unlink(4, 3),
        submit(5, 0, 3, 0, length=4, packets=1, data=b"wxyz", iso=bytes(16)),  # iso OUT
        submit(6, 1, 0, 0x001, length=8),  # EP0 IN again, after the variable-length ones
    ]
    expected = b"".join(relay.fix_submit(u[:48]) + u[48:] if i in (0, 5) else u for i, u in enumerate(urbs))

    for _ in range(50):
        try:
            client = socket.create_connection(("127.0.0.1", listen_port))
            break
        except ConnectionRefusedError:
            time.sleep(0.1)
    with client:
        client.sendall(req)
        reply = recv_all(client, 320)
        assert struct.unpack_from(">HHI", reply) == (0x111, 0x0003, 0), reply[:8]
        # Split awkwardly to make sure parsing doesn't depend on packet boundaries.
        stream = b"".join(urbs)
        for i in range(0, len(stream), 13):
            client.sendall(stream[i : i + 13])
        assert recv_all(client, 17) == b"reply-from-device"

    assert got["req"] == req
    assert got["urbs"] == expected, "relay changed more than EP0 IN URB_SHORT_NOT_OK"
    assert struct.unpack_from(">I", got["urbs"], 20)[0] == 0x200
    print("usbip-relay: all tests passed")


if __name__ == "__main__":
    main()
