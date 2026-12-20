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
import secrets
import select
import socket
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

AGENT = Path("/usr/lib/orbit-connect/orbit_connect/egress_agent.py")
STATE = Path("/run/orbit-connect-egress.json")
CONFIG = Path("/etc/orbit-connect-egress.json")
UNIT = "orbit-connect-egress.service"
TABLE = "inet orbit_connect"
CHAIN = "orbit_connect_output"
ENV = {"PATH": "/usr/sbin:/usr/bin", "LANG": "C"}
PROTOCOL = 2
LEASE = 8
APPROVAL = Path("/run/orbit-connect-approval")
PROBE_MARK = 0x4F5242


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


def endpoint_rule(value: str) -> str:
    if not value:
        return ""
    entries = value.split(",")
    if len(entries) > 8:
        raise ValueError("Too many exceptions")
    return "\n".join(single_endpoint(item.strip()) for item in entries)


def single_endpoint(value: str) -> str:
    protocol, address, raw_port = value.split(":")
    port = int(raw_port)
    if protocol not in ("tcp", "udp") or not 1 <= port <= 65535 or port in (53, 853):
        raise ValueError("Invalid server")
    ip = ipaddress.IPv4Address(address)
    if address == "1.1.1.1" or ip.is_multicast or ip.is_unspecified or ip.is_reserved or ip.is_loopback:
        raise ValueError("Invalid address")
    return f"add rule {TABLE} {CHAIN} ip daddr {ip} {protocol} dport {port} accept"


def rules(existing: bool, endpoint: str = "") -> str:
    # A default-drop base chain covers established connections as well.
    replace = f"delete table {TABLE}\n" if existing else ""
    return replace + f"""create table {TABLE}
add set {TABLE} lease {{ type iface_index . ipv4_addr; flags timeout; timeout {LEASE}s; }}
add chain {TABLE} {CHAIN} {{ type filter hook output priority 50; policy drop; }}
add rule {TABLE} {CHAIN} oifname "lo" accept
{endpoint_rule(endpoint)}
add rule {TABLE} {CHAIN} ip6 daddr {{ fe80::/10, ff02::/16 }} icmpv6 type {{ nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert }} accept
add rule {TABLE} {CHAIN} ip6 daddr ff02::1:2 udp sport 546 udp dport 547 accept
add rule {TABLE} {CHAIN} ip daddr 255.255.255.255 udp sport 68 udp dport 67 accept
add rule {TABLE} {CHAIN} ip daddr 1.1.1.1 tcp dport 443 meta skuid 0 meta mark {PROBE_MARK} accept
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


def tunnel_route() -> tuple[int, str, str]:
    def route(destination: str) -> tuple[str, str]:
        row = json.loads(run("ip", "-j", "route", "get", destination))[0]
        return row["dev"], str(ipaddress.IPv4Address(row["prefsrc"]))

    device, source = route("1.1.1.1")
    if route("9.9.9.9") != (device, source):
        raise ValueError("Inconsistent route")
    link = json.loads(run("ip", "-j", "-d", "link", "show", "dev", device))[0]
    info = link["linkinfo"]
    kind = info["info_kind"]
    if kind != "wireguard" and not (kind == "tun" and info["info_data"]["type"] == "tun"):
        raise ValueError("Unprotected interface")
    index = socket.if_nametoindex(device)
    if "UP" not in link["flags"] or link["ifindex"] != index:
        raise ValueError("Route changed")
    return index, source, device


def probe() -> tuple[int, str, str]:
    index, address, device = tunnel_route()

    def connect(target, timeout, source_address):
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.settimeout(timeout)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, device.encode() + b"\0")
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, PROBE_MARK)
            sock.bind((address, 0))
            sock.connect(target)
            return sock
        except BaseException:
            sock.close()
            raise

    connection = http.client.HTTPSConnection("1.1.1.1", timeout=3)
    connection._create_connection = connect
    try:
        connection.connect()
        source = connection.sock.getsockname()[0]
        if source != address:
            raise ValueError("Unexpected route")
        connection.request("GET", "/cdn-cgi/trace", headers={"User-Agent": "OrbitConnect"})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError("Invalid probe response")
        body = response.read(4097)
        if len(body) > 4096:
            raise ValueError("Oversized response")
        value, = [line[3:] for line in body.decode().splitlines() if line.startswith("ip=")]
        if tunnel_route() != (index, address, device):
            raise ValueError("Route changed during probe")
        return index, source, public_ip(value)
    finally:
        connection.close()


def report(state: str, expected: str, measured: str = "", challenge: str = "") -> None:
    with tempfile.NamedTemporaryFile(dir=STATE.parent, mode="w", delete=False) as fp:
        json.dump(dict(protocol=PROTOCOL, endpoint=os.environ.get("ORBIT_EGRESS_ENDPOINT", ""),
                       pid=os.getpid(), state=state, challenge=challenge, expected_ip=expected, measured_ip=measured,
                       updated=time.clock_gettime(time.CLOCK_BOOTTIME)), fp)
        # Only root and the invoking account's primary group can read the address.
        os.fchown(fp.fileno(), 0, int(os.environ["ORBIT_EGRESS_GID"]))
        os.fchmod(fp.fileno(), 0o640)
    os.replace(fp.name, STATE)


class RouteGuard:
    def __init__(self, expected: str):
        self.expected = expected
        self.route = None
        self.challenge = ""
        self.authorized = False

    def apply(self, result: tuple[int, str, str] | None) -> None:
        route = result[:2] if result and result[2] == self.expected else None
        if not route or self.route != route:
            set_lease()
            self.route = route
            self.authorized = False
            self.challenge = secrets.token_hex(16) if route else ""
            APPROVAL.unlink(missing_ok=True)
        if not route:
            report("blocked", self.expected, result[2] if result else "")
            return
        if not self.authorized:
            report("pending", self.expected, self.expected, self.challenge)
            return
        set_lease(route)
        report("trusted", self.expected, self.expected)

    def consume_approval(self) -> None:
        # Called before starting a fresh probe, never while a probe is in flight.
        try:
            token = APPROVAL.read_text()
        except FileNotFoundError:
            return
        APPROVAL.unlink(missing_ok=True)
        if self.challenge and secrets.compare_digest(token, self.challenge):
            self.authorized = True
            self.challenge = ""


def monitor(expected: str) -> None:
    guard = RouteGuard(expected)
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
                    guard.apply(None)
                    if future:
                        future.cancel()
                    future = None
                    due = 0.0
                previous = now
                if future is None and now >= due:
                    guard.consume_approval()
                    start = now
                    future = pool.submit(probe)
                if select.select([events], [], [], 0.2)[0]:
                    guard.apply(None)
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
                    if now - previous >= 2 or select.select([events], [], [], 0)[0]:
                        result = None
                    guard.apply(result)
                    future = None
                    due = now + 2


def save_policy(config: dict) -> None:
    with tempfile.NamedTemporaryFile(dir=CONFIG.parent, mode="w", delete=False) as fp:
        json.dump(config, fp)
        fp.flush()
        os.fsync(fp.fileno())
    os.replace(fp.name, CONFIG)


def control(args: list[str]) -> None:
    if len(args) == 2 and args[0] == "exceptions":
        endpoint_rule(args[1])
        config = json.loads(CONFIG.read_text())
        public_ip(config["expected"])
        # Stop the old writer before replacing its lease set. ExecStopPost
        # keeps a default-drop chain in place, even if the new start fails.
        run("systemctl", "stop", UNIT)
        APPROVAL.unlink(missing_ok=True)
        save_policy({**config, "endpoint": args[1]})
        service("lock")
        run("systemctl", "start", UNIT)
        return
    if args == ["close"] and CONFIG.exists():
        run("systemctl", "restart", UNIT)
        return
    if len(args) == 2 and args[0] == "approve":
        state = json.loads(STATE.read_text())
        age = time.clock_gettime(time.CLOCK_BOOTTIME) - state["updated"]
        if (state["state"] != "pending" or not 0 <= age < LEASE - 1
                or not args[1] or args[1] != state["challenge"]):
            raise ValueError("Expired request")
        with tempfile.NamedTemporaryFile(dir=APPROVAL.parent, mode="w", delete=False) as fp:
            fp.write(args[1])
        os.replace(fp.name, APPROVAL)
        return
    if args == ["disable"]:
        if not CONFIG.exists() and not STATE.exists() and not owned_table():
            return
        loaded = run("systemctl", "show", UNIT, "--property=LoadState", "--value").strip()
        if loaded != "not-found":
            run("systemctl", "stop", UNIT)
        if CONFIG.exists():
            run("systemctl", "disable", UNIT)
        if owned_table():
            run("nft", "-f", "-", data=f"delete table {TABLE}\n")
        APPROVAL.unlink(missing_ok=True)
        CONFIG.unlink(missing_ok=True)
        STATE.unlink(missing_ok=True)
        return
    if len(args) not in (2, 3) or args[0] != "enable":
        raise ValueError("Invalid command")
    expected = public_ip(args[1])
    endpoint = args[2] if len(args) == 3 else ""
    endpoint_rule(endpoint)
    if CONFIG.exists() or STATE.exists() or owned_table():
        raise RuntimeError("Already enabled")
    group = pwd.getpwuid(int(os.environ["PKEXEC_UID"])).pw_gid
    save_policy({"expected": expected, "group": group, "endpoint": endpoint})
    service("lock")
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", "--now", UNIT)
    for _ in range(50):
        if STATE.exists():
            return
        time.sleep(0.1)
    raise RuntimeError("No confirmation")


def service(action: str) -> None:
    if action == "lock":
        STATE.unlink(missing_ok=True)
        existing = owned_table()
        try:
            endpoint = json.loads(CONFIG.read_text()).get("endpoint", "")
            run("nft", "-f", "-", data=rules(existing, endpoint))
        except (OSError, ValueError, AttributeError, TypeError, subprocess.SubprocessError):
            run("nft", "-f", "-", data=rules(owned_table()))
            raise
        return
    config = json.loads(CONFIG.read_text())
    os.environ["ORBIT_EGRESS_GID"] = str(int(config["group"]))
    os.environ["ORBIT_EGRESS_ENDPOINT"] = config.get("endpoint", "")
    monitor(public_ip(config["expected"]))


if __name__ == "__main__":
    if os.geteuid() != 0 or Path(__file__) != AGENT or not sys.flags.isolated:
        sys.exit(1)
    if sys.argv[1:] in (["lock"], ["monitor"]) and "PKEXEC_UID" not in os.environ:
        service(sys.argv[1])
    else:
        with open("/run/orbit-connect-egress.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            control(sys.argv[1:])
