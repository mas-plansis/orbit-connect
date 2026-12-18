#!/usr/bin/python3 -I
"""System-package-only egress helper. Never import code from the GUI process."""
from __future__ import annotations

import fcntl
import http.client
import ipaddress
import json
import os
import pwd
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

AGENT = Path("/usr/lib/orbit-connect/orbit_connect/egress_agent.py")
STATE = Path("/run/orbit-connect-egress.json")
UNIT = "orbit-connect-egress.service"
TABLE = "inet orbit_connect"
CHAIN = "orbit_connect_output"
ENV = {"PATH": "/usr/sbin:/usr/bin", "LANG": "C"}
LEASE = 12


def public_ip(value: str) -> str:
    ip = ipaddress.IPv4Address(value)
    if not ip.is_global or ip.is_multicast:
        raise ValueError("Invalid public IPv4 address")
    return str(ip)


def run(*args: str, data: str | None = None) -> str:
    return subprocess.run(
        args, check=True, input=data, text=True, capture_output=True, timeout=8,
        env=ENV, cwd="/",
    ).stdout


def rules(existing: bool) -> str:
    # A default-drop base chain covers established connections as well.
    replace = f"delete table {TABLE}\n" if existing else ""
    return replace + f"""create table {TABLE}
add set {TABLE} lease {{ type iface_index . ipv4_addr; flags timeout; timeout {LEASE}s; }}
add chain {TABLE} {CHAIN} {{ type filter hook output priority 50; policy drop; }}
add rule {TABLE} {CHAIN} oifname "lo" accept
add rule {TABLE} {CHAIN} ip daddr {{ 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 }} accept
add rule {TABLE} {CHAIN} ip6 daddr {{ fc00::/7, fe80::/10 }} accept
add rule {TABLE} {CHAIN} ip6 daddr ff02::/16 meta l4proto 58 accept
add rule {TABLE} {CHAIN} ip6 daddr ff02::1:2 udp sport 546 udp dport 547 accept
add rule {TABLE} {CHAIN} ip daddr 255.255.255.255 udp sport 68 udp dport 67 accept
add rule {TABLE} {CHAIN} ip daddr 1.1.1.1 tcp dport 443 meta skuid 0 accept
add rule {TABLE} {CHAIN} meta oif . ip saddr @lease accept
"""


def owned_table() -> bool:
    tables = run("nft", "list", "tables").splitlines()
    if f"table {TABLE}" not in tables:
        return False
    if f"chain {CHAIN} {{" not in run("nft", "list", "table", *TABLE.split()):
        raise RuntimeError("Unrecognized table")
    return True


def set_lease(route: tuple[int, str] | None = None) -> None:
    batch = f"flush set {TABLE} lease\n"
    if route:
        index, address = route
        if not 0 < int(index) < 2**31:
            raise ValueError("Invalid interface")
        source = ipaddress.IPv4Address(address)
        batch += f"add element {TABLE} lease {{ {int(index)} . {source} timeout {LEASE}s }}\n"
    run("nft", "-f", "-", data=batch)


def probe() -> tuple[int, str, str]:
    route = json.loads(run("ip", "-j", "route", "get", "1.1.1.1"))[0]
    index = socket.if_nametoindex(route["dev"])
    # No proxies, redirects, DNS, cookies or caller-provided endpoints.
    connection = http.client.HTTPSConnection("1.1.1.1", timeout=3)
    try:
        connection.connect()
        source = connection.sock.getsockname()[0]
        if source != route["prefsrc"]:
            raise ValueError("Unexpected route")
        connection.request("GET", "/cdn-cgi/trace", headers={"User-Agent": "OrbitConnect"})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError("Invalid probe response")
        body = response.read(4097)
        if len(body) > 4096:
            raise ValueError("Oversized response")
        value, = [line[3:] for line in body.decode().splitlines() if line.startswith("ip=")]
        return index, source, public_ip(value)
    finally:
        connection.close()


def report(state: str, expected: str, measured: str = "") -> None:
    with tempfile.NamedTemporaryFile(dir=STATE.parent, mode="w", delete=False) as fp:
        json.dump(dict(pid=os.getpid(), state=state, expected_ip=expected, measured_ip=measured,
                       updated=time.clock_gettime(time.CLOCK_BOOTTIME)), fp)
        # Only root and the invoking account's primary group can read the address.
        os.fchown(fp.fileno(), 0, int(os.environ["ORBIT_EGRESS_GID"]))
        os.fchmod(fp.fileno(), 0o640)
    os.replace(fp.name, STATE)


def apply_result(expected: str, result: tuple[int, str, str] | None) -> None:
    if result and result[2] == expected:
        set_lease((result[0], result[1]))
        report("trusted", expected, result[2])
    else:
        set_lease()
        report("blocked", expected, result[2] if result else "")


def monitor(expected: str) -> None:
    run("nft", "-f", "-", data=rules(owned_table()))
    report("checking", expected)
    # Netlink events invalidate even an in-flight probe. Kernel set elements
    # expire independently if this process stalls or is killed.
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE) as events:
        # RTMGRP_LINK | IPV4_IFADDR | IPV4_ROUTE | IPV6_IFADDR | IPV6_ROUTE
        events.bind((0, 0x551))
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = None
            due = 0.0
            previous = time.clock_gettime(time.CLOCK_BOOTTIME)
            while True:
                now = time.clock_gettime(time.CLOCK_BOOTTIME)
                if now - previous >= 2:
                    # On resume, discard measurements started before suspend.
                    apply_result(expected, None)
                    if future:
                        future.cancel()
                    future = None
                    due = 0.0
                previous = now
                if future is None and now >= due:
                    start = now
                    future = pool.submit(probe)
                if select.select([events], [], [], 0.2)[0]:
                    apply_result(expected, None)
                    events.recv(65536)
                    while select.select([events], [], [], 0)[0]:
                        events.recv(65536)
                    if future:
                        future.cancel()
                    future = None
                    due = 0.0
                    continue
                now = time.clock_gettime(time.CLOCK_BOOTTIME)
                if future and (future.done() or now - start > 5):
                    try:
                        result = future.result(timeout=0) if now - start <= 5 else None
                    except Exception:
                        result = None
                    apply_result(expected, result)
                    future = None
                    due = now + 4


def control(args: list[str]) -> None:
    if args == ["disable"]:
        if not STATE.exists() and not owned_table():
            return
        loaded = run("systemctl", "show", UNIT, "--property=LoadState", "--value").strip()
        if loaded != "not-found":
            run("systemctl", "stop", UNIT)
        if owned_table():
            run("nft", "-f", "-", data=f"delete table {TABLE}\n")
        STATE.unlink(missing_ok=True)
        return
    if len(args) != 2 or args[0] != "enable":
        raise ValueError("Invalid command")
    expected = public_ip(args[1])
    if STATE.exists() or owned_table():
        raise RuntimeError("Already enabled")
    group = pwd.getpwuid(int(os.environ["PKEXEC_UID"])).pw_gid
    run("systemd-run", "--setenv=ORBIT_EGRESS_GID=" + str(group), "--collect", "--unit=" + UNIT, "--property=Restart=on-failure",
        "--property=RestartSec=2", "--property=NoNewPrivileges=yes",
        "--property=ProtectSystem=strict", "--property=ReadWritePaths=/run",
        "--property=ProtectHome=yes", "--property=CapabilityBoundingSet=CAP_NET_ADMIN CAP_CHOWN",
        str(AGENT), "monitor", expected)
    for _ in range(50):
        if STATE.exists():
            return
        time.sleep(0.1)
    run("systemctl", "stop", UNIT)
    if owned_table():
        run("nft", "-f", "-", data=f"delete table {TABLE}\n")
    STATE.unlink(missing_ok=True)
    raise RuntimeError("No confirmation")


if __name__ == "__main__":
    if os.geteuid() != 0 or Path(__file__) != AGENT or not sys.flags.isolated:
        sys.exit(1)
    if len(sys.argv) == 3 and sys.argv[1] == "monitor" and "PKEXEC_UID" not in os.environ:
        monitor(public_ip(sys.argv[2]))
    else:
        with open("/run/orbit-connect-egress.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            control(sys.argv[1:])
