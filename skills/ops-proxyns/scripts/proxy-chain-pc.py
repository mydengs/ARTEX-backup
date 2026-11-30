#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
proxy-chain-pc.py -- SSH ProxyCommand with multi-hop automatic failover.

Wire into ~/.ssh/config as:
    Host *
        ProxyCommand ~/.proxy-chain/proxy-chain-pc.py %h %p

Behaviour:
    1. Walk the hop list in order, trying each hop's local SOCKS5 port.
    2. First hop that completes a SOCKS5 handshake becomes the exit.
    3. All hops dead -> plain TCP direct (local exit IP).
    4. If the target IS one of the hops, that hop is skipped (no self-loop).

CRITICAL: stdout is the SSH protocol stream. All diagnostics must go to stderr.

Hop list file: ~/.proxy-chain/fleet.txt, one 'alias:localport' per line.
"""
import os
import socket
import struct
import sys
import threading

HOME = os.path.expanduser("~")
CHAIN_DIR = os.path.join(HOME, ".proxy-chain")
FLEET_FILE = os.path.join(CHAIN_DIR, "fleet.txt")
LEGACY_FILE = os.path.join(CHAIN_DIR, "hops")
PORT_BASE = 1080
HANDSHAKE_TIMEOUT = 6.0


def log(msg):
    sys.stderr.write("[pc] %s\n" % msg)
    sys.stderr.flush()


def load_hops():
    """Return [(alias, local_socks_port), ...] in configured priority order."""
    out = []
    if os.path.exists(FLEET_FILE):
        with open(FLEET_FILE) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                if ":" in line:
                    a, p = line.rsplit(":", 1)
                    try:
                        out.append((a.strip(), int(p)))
                    except ValueError:
                        continue
                else:
                    out.append((line, PORT_BASE + len(out)))
        return out
    if os.path.exists(LEGACY_FILE):
        with open(LEGACY_FILE) as f:
            for line in f:
                a = line.strip()
                if a and not a.startswith("#"):
                    out.append((a, PORT_BASE + len(out)))
    return out


def target_alias_map():
    """Parse ~/.ssh/config -> {hostname: [alias, ...]} so we can skip self."""
    m = {}
    cfg = os.path.join(HOME, ".ssh", "config")
    if not os.path.exists(cfg):
        return m
    cur, hostname = [], None

    def flush():
        if hostname:
            for a in cur:
                m.setdefault(a, hostname)

    with open(cfg) as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split(None, 1)
            if len(parts) < 2:
                continue
            k, v = parts[0].lower(), parts[1].strip()
            if k == "host":
                flush()
                cur, hostname = v.split(), None
            elif k == "hostname":
                hostname = v
    flush()
    rev = {}
    for a, h in m.items():
        rev.setdefault(h, []).append(a)
    return rev


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise IOError("peer closed during SOCKS handshake")
        buf += chunk
    return buf


SOCKS_ERRORS = {
    1: "general failure", 2: "not allowed", 3: "network unreachable",
    4: "host unreachable", 5: "connection refused", 6: "TTL expired",
    7: "command not supported", 8: "addr type not supported",
}


def socks5_connect(local_port, host, port, timeout=HANDSHAKE_TIMEOUT):
    """Open host:port through the local SOCKS5 listener; return a live socket."""
    s = socket.create_connection(("127.0.0.1", local_port), timeout=timeout)
    s.settimeout(timeout)
    s.sendall(b"\x05\x01\x00")                      # no-auth
    if recv_exact(s, 2) != b"\x05\x00":
        s.close()
        raise IOError("SOCKS5 auth negotiation failed")

    hb = host.encode("idna") if host.isascii() else host.encode("utf-8")
    if len(hb) > 255:
        s.close()
        raise IOError("hostname too long")
    s.sendall(b"\x05\x01\x00\x03" + bytes([len(hb)]) + hb + struct.pack("!H", port))

    head = recv_exact(s, 4)
    if head[0] != 5:
        s.close()
        raise IOError("bad SOCKS version")
    if head[1] != 0:
        s.close()
        raise IOError("SOCKS refused: %s" % SOCKS_ERRORS.get(head[1], head[1]))
    atyp = head[3]
    if atyp == 1:
        recv_exact(s, 6)
    elif atyp == 3:
        recv_exact(s, recv_exact(s, 1)[0] + 2)
    elif atyp == 4:
        recv_exact(s, 18)
    s.settimeout(None)
    return s


class StdioSock(object):
    """Adapt stdin/stdout to the socket interface relay() expects."""

    def __init__(self):
        self.r = sys.stdin.buffer
        self.w = sys.stdout.buffer

    def recv(self, n):
        return self.r.read1(n) if hasattr(self.r, "read1") else self.r.read(n)

    def sendall(self, data):
        self.w.write(data)
        self.w.flush()

    def shutdown(self, how):
        try:
            self.w.flush()
        except Exception:
            pass


def relay(a, b):
    def pump(src, dst):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except Exception:
            pass
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except Exception:
                pass

    t = threading.Thread(target=pump, args=(a, b), daemon=True)
    t.start()
    pump(b, a)
    t.join(timeout=5)


def main():
    if len(sys.argv) < 3:
        log("usage: proxy-chain-pc.py <host> <port>")
        return 2
    dst_host = sys.argv[1]
    try:
        dst_port = int(sys.argv[2])
    except ValueError:
        log("bad port: %s" % sys.argv[2])
        return 2

    hops = load_hops()
    skip = set(target_alias_map().get(dst_host, []))

    last_err = None
    for alias, lport in hops:
        if alias in skip:
            log("skip %s (is the target itself)" % alias)
            continue
        try:
            s = socks5_connect(lport, dst_host, dst_port)
            log("via hop %s -> %s:%d" % (alias, dst_host, dst_port))
            relay(s, StdioSock())
            return 0
        except Exception as e:
            last_err = e
            log("hop %s failed: %s" % (alias, e))

    log("all hops down, falling back to direct (local exit IP)")
    try:
        s = socket.create_connection((dst_host, dst_port), timeout=20)
        log("direct ok -> %s:%d" % (dst_host, dst_port))
        relay(s, StdioSock())
        return 0
    except Exception as e:
        log("direct failed too: %s (last hop error: %s)" % (e, last_err))
        return 1


if __name__ == "__main__":
    sys.exit(main())
