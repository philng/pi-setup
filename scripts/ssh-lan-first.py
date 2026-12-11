#!/usr/bin/env python3
"""SSH ProxyCommand: reach a Pi over the LAN first, over the tailnet if not.

    ProxyCommand ssh-lan-first.py <lan-address> <port> <tailnet-name>

Tries each address in turn (a few seconds each) and relays SSH through the first
that answers. ansible/inventory/group_vars/pis.yml sets it for every Pi, with
HostKeyAlias=<inventory name>, so both ways check the same known_hosts entry and
switching between them never asks about host keys.

When nothing answers it prints one line in ssh's own wording, so the hints in
scripts/ssh-hints.sh (make ping) still apply. Standard library only: runs with
the Python Ansible runs with, on Linux, macOS and WSL.

PI_LAN_TIMEOUT (seconds, default 3) sets how long the LAN gets to answer; the
last address (the tailnet) gets at least 10.
"""
import os
import socket
import sys
import threading


def connect(addresses, port, timeout):
    """Return a socket to the first address that accepts, or (None, error line)."""
    unresolved, last = [], None
    for i, address in enumerate(addresses):
        last_try = i == len(addresses) - 1
        try:  # the last address (the tailnet) may need a moment longer
            sock = socket.create_connection((address, port), timeout=max(timeout, 10) if last_try else timeout)
        except socket.gaierror as e:
            unresolved.append((address, e.strerror or str(e)))
            continue
        except OSError as e:
            reason = "Operation timed out" if isinstance(e, socket.timeout) else (e.strerror or str(e))
            last = f"ssh: connect to host {address} port {port}: {reason}"
            continue
        sock.settimeout(None)
        return sock, None
    if last:  # something resolved but didn't answer: that's the useful error
        return None, last
    names = " or ".join(a for a, _ in unresolved)
    return None, f"ssh: Could not resolve hostname {names}: {unresolved[-1][1]}"


def relay(sock):
    def to_stdout():
        try:
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                os.write(1, data)
        except OSError:
            pass
        os._exit(0)  # the Pi closed the connection: we're done

    threading.Thread(target=to_stdout, daemon=True).start()
    try:
        while True:
            data = os.read(0, 65536)
            if not data:
                break
            sock.sendall(data)
        sock.shutdown(socket.SHUT_WR)
    except OSError:
        os._exit(0)
    threading.Event().wait()  # until the Pi's side closes


def main(argv):
    if len(argv) < 3:
        print("usage: ssh-lan-first.py <lan-address> <port> [<tailnet-name>...]", file=sys.stderr)
        return 255
    lan, port, others = argv[0], int(argv[1]), argv[2:]
    addresses = list(dict.fromkeys([lan, *others]))  # drop repeats, keep order
    timeout = float(os.environ.get("PI_LAN_TIMEOUT", "3"))
    sock, error = connect(addresses, port, timeout)
    if sock is None:
        print(error, file=sys.stderr)
        return 255
    relay(sock)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
