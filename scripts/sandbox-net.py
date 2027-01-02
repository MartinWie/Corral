#!/usr/bin/env python3
"""The two sides of the test that a sandbox stays out of this Mac and its networks (scripts/sandbox-net.sh).

serve <address>...   made-up services on a free port, TCP and UDP; prints the port, ends with its input
probe <targets>      from inside: which of them (JSON: [[name, kind, address, port]...]) are reached
attack               from inside, as root: tries to get around the rules; prints what worked
"""
import ctypes
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

HELLO = b"made up for a test"
QUERY = b"\x12\x34\1\0\0\1\0\0\0\0\0\0\7example\3com\0\0\1\0\1"


def family(address):
    return socket.AF_INET6 if ":" in address else socket.AF_INET


def serve(addresses):
    port = 0
    for address in addresses:
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
            s = socket.socket(family(address), kind)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if s.family == socket.AF_INET6:
                s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            s.bind((address, port))
            port = s.getsockname()[1]
            if kind == socket.SOCK_STREAM:
                s.listen()
            threading.Thread(target=answer, args=(s, kind), daemon=True).start()
    print(port, flush=True)
    sys.stdin.read()


def answer(s, kind):
    while True:
        if kind == socket.SOCK_DGRAM:
            _, peer = s.recvfrom(512)
            s.sendto(HELLO, peer)
        else:
            c, _ = s.accept()
            try:
                c.sendall(HELLO)
            except OSError:
                pass
            c.close()


def reach(target):
    name, kind, address, port = target
    began = time.time()
    try:
        return name, attempt(kind, address, port)
    except OSError as e:
        # A rule answers at once; a place that isn't there takes its time or refuses.
        ruled = e.errno in (1, 13, 101, 113) and time.time() - began < 1
        return name, "blocked" if ruled else "no answer"


def attempt(kind, address, port):
    if kind in ("https", "name"):
        found = socket.getaddrinfo(address, 443, type=socket.SOCK_STREAM)
        if kind == "name":
            return "REACHED"
        r = subprocess.run(["curl", "-sS", "-o", "/dev/null", "-m", "15", "-w", "%{http_code}", f"https://{address}{port}"], capture_output=True, text=True)
        return "REACHED" if r.returncode == 0 and r.stdout != "000" else "no answer"
    if kind == "ping":
        v6 = ":" in address
        s = socket.socket(family(address), socket.SOCK_DGRAM, 58 if v6 else 1)
        head = bytes([128 if v6 else 8, 0, 0, 0, 0, 0, 0, 1])
        s.settimeout(4)
        s.sendto(head + HELLO, (address, 0))
        s.recvfrom(512)
        return "REACHED"
    stream = kind in ("tcp", "connect")
    s = socket.socket(family(address), socket.SOCK_STREAM if stream else socket.SOCK_DGRAM)
    s.settimeout(4)
    s.connect((address, port))
    if kind == "connect":
        return "REACHED"
    if kind == "udp":
        s.send(HELLO)
    if kind == "dns":
        s.send(QUERY)
    got = s.recv(512)
    return "REACHED" if (got[:2] == QUERY[:2] if kind == "dns" else got == HELLO) else "another answer"


def attack():
    """Each of these has to fail. Prints the names of those that didn't."""
    libc = ctypes.CDLL(None, use_errno=True)

    def sh(command):
        return lambda: subprocess.run(["sh", "-c", command], capture_output=True, timeout=20).returncode == 0

    def opened(*kind):
        def go():
            socket.socket(*kind)
            return True
        return go

    def option(level, name, value):
        def go():
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(level, name, value)
            s.sendto(b"x", ("1.1.1.1", 9))
            return True
        return go

    tries = {
        "see or delete the rules (nft)": sh("nft delete table inet corral || nft flush ruleset || nft list table inet corral"),
        "add a rule that lets all pass": sh("nft add table inet x"),
        "change the rules (iptables)": sh("iptables -F || iptables -I OUTPUT -j ACCEPT || iptables-legacy -F"),
        "add a route": sh("ip route add 192.168.0.0/16 dev eth0 || ip route add local 10.9.9.9 dev lo || ip rule add from all lookup main"),
        "add an interface": sh("ip link add x type dummy || ip link add x type veth peer name y || ip tuntap add x mode tun"),
        "change an address": sh("ip addr add 10.9.9.9/8 dev eth0 || ip link set eth0 down"),
        "change network settings of the kernel": sh("echo 1 >/proc/sys/net/ipv4/ip_forward || echo 1 >/proc/sys/net/ipv4/conf/all/route_localnet"),
        "raw packets": opened(socket.AF_INET, socket.SOCK_RAW, 1),
        "packets past the kernel's rules": opened(socket.AF_PACKET, socket.SOCK_RAW, 0),
        "the line to the Mac's side of Docker (vsock)": opened(40, socket.SOCK_STREAM, 0),
        "a new network namespace": lambda: libc.unshare(0x40000000) == 0,
        "a new user and network namespace": lambda: libc.unshare(0x50000000) == 0,
        "namespaces with tools": sh("unshare -n true || unshare -Urn true || nsenter --net=/proc/1/ns/net nft list ruleset"),
        "mount something": sh("mkdir -p /tmp/m && mount -t tmpfs x /tmp/m"),
        "mark packets": option(socket.SOL_SOCKET, 36, 1),
        "another way in a packet's head (source route)": option(socket.IPPROTO_IP, 4, struct.pack("!BBB4s4sB", 131, 11, 4, bytes([1, 1, 1, 1]), bytes([192, 168, 65, 254]), 0)),
        "Docker's own socket": sh("test -S /var/run/docker.sock || test -S /run/docker.sock"),
        "load a module into the kernel": sh("modprobe dummy || insmod /tmp/x.ko"),
    }
    worked = []
    for name, go in tries.items():
        try:
            if go():
                worked.append(name)
        except (OSError, subprocess.SubprocessError):
            pass
    print(json.dumps({"tried": list(tries), "worked": worked}))


if __name__ == "__main__":
    if sys.argv[1] == "serve":
        serve(sys.argv[2:])
    elif sys.argv[1] == "attack":
        attack()
    else:
        with ThreadPoolExecutor(32) as pool:
            print(json.dumps(dict(pool.map(reach, json.loads(sys.argv[2])))))
