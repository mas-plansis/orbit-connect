"""Run only in a fresh Docker container with --network none --cap-add NET_ADMIN."""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
from unittest.mock import patch
from multiprocessing import get_context
import tempfile
from pathlib import Path
import socket
import time

from orbit_connect import egress_agent as agent, core

run = agent.run


def send(address, port=443):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        try:
            sock.sendto(b"test", (address, port))
        except OSError:
            # WireGuard has no peer. Check the kernel verdict instead.
            pass


def connect_panel(port):
    # A dummy LAN has no peer. Count SYN packets at the actual kernel verdict.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setblocking(False)
        sock.connect_ex(("192.168.1.1", port))


def count():
    rules = run("nft", "-j", "list", "chain", "inet", "orbit_connect", agent.CHAIN)
    return sum(expr["counter"]["packets"] for row in json.loads(rules)["nftables"]
               for expr in row.get("rule", {}).get("expr", []) if "counter" in expr)


def simulated_exit():
    index, address, _ = agent.tunnel_route()
    return index, address, "8.8.8.8"


def wait_state(state):
    for _ in range(100):
        if agent.STATE.exists():
            status = json.loads(agent.STATE.read_text())
            if status["state"] == state:
                return status
        time.sleep(0.1)
    raise AssertionError(f"Timed out waiting for {state}")


def lifecycle():
    with tempfile.TemporaryDirectory() as directory:
        agent.CONFIG = Path(directory) / "config"
        agent.STATE = Path(directory) / "state"
        agent.APPROVAL = Path(directory) / "approval"
        agent.CONFIG.write_text(json.dumps({"expected": "8.8.8.8", "group": 0}))
        agent.probe = simulated_exit
        old = None
        for _ in range(2):
            agent.service("lock")
            process = get_context("fork").Process(target=agent.service, args=("monitor",))
            process.start()
            try:
                pending = wait_state("pending")
                assert not leased() and pending["challenge"] != old
                if old:
                    try:
                        agent.control(["approve", old])
                    except ValueError:
                        pass
                    else:
                        raise AssertionError("Replayed approval")
                old = pending["challenge"]
                agent.control(["approve", old])
                wait_state("trusted")
                assert leased()
                run("ip", "link", "set", "guard0", "down")
                wait_state("blocked")
                assert not leased()
                run("ip", "link", "set", "guard0", "up")
                run("ip", "route", "replace", "default", "dev", "guard0", "metric", "10")
                assert wait_state("pending")["challenge"] != old
                assert not leased()
            finally:
                process.terminate()
                process.join(5)
                agent.service("lock")
        print("Monitor passed: consent, netlink withdrawal, reconnect, restart, replay")


def leased():
    return "192.0.2.2" in run("nft", "list", "set", "inet", "orbit_connect", "lease")


def panel_exchange():
    # Keep both peers inside this isolated namespace. Remove the loopback pass
    # so the client must match the generated exceptions, even for local peers.
    host = "10.42.8.254"
    run("ip", "addr", "add", host + "/32", "dev", "lo")

    class Panel(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/api/v1/health":
                data = {"orbit_version": "test"}
            elif self.path == "/api/v1/client/status" and self.headers.get("Authorization") == "Bearer synthetic":
                data = {"using_orbit": True, "device": "synthetic"}
            else:
                self.send_error(403)
                return
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps(data).encode())

        def log_message(self, *_):
            pass

    with HTTPServer((host, 3000), Panel) as panel, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as peer:
        peer.bind((host, 8443))
        peer.settimeout(0.5)
        worker = Thread(target=panel.serve_forever, daemon=True)
        worker.start()
        try:
            def apply(entries):
                rules = agent.rules(True, entries)
                marker = 'oifname "lo" accept'
                assert marker in rules
                reply = f'oifname "lo" ip saddr {host} tcp sport 3000 accept'
                run("nft", "-f", "-", data=rules.replace(marker, reply))

            api = core.OrbitAPI("test", timeout=0.5)
            apply(f"tcp:{host}:3000,udp:{host}:8443")
            with patch.object(core, "default_gateway", return_value=host), \
                    patch.object(core, "gateway_hardware", return_value="test-router"), \
                    patch.object(api.settings, "load") as settings:
                url = api.discover("http://10.1.2.3:3000")
                settings.return_value = {"home_router": api.fingerprint(url, "synthetic")}
                assert api.status(url, "synthetic")["using_orbit"]
                send(host, 8443)
                assert peer.recv(16) == b"test"
                apply("")
                try:
                    api.status(url, "synthetic")
                except core.OrbitError as exc:
                    assert isinstance(exc.__cause__, OSError), "Expected a blocked socket"
                else:
                    raise AssertionError("Revoked panel still accessible")
            send(host, 8443)
            try:
                peer.recv(16)
            except socket.timeout:
                pass
            else:
                raise AssertionError("Revoked peer still accessible")
        finally:
            panel.shutdown()
            worker.join(2)
    print("Blocked exchange passed: panel discovery, authenticated status, UDP, revocation")


def main():
    active = json.loads(run("ip", "-j", "link", "show"))
    if (not Path("/.dockerenv").exists() or [row["ifname"] for row in active if "UP" in row["flags"]] != ["lo"]
            or run("ip", "route") or run("nft", "list", "tables")):
        raise RuntimeError("Requires a clean isolated test container")
    for name, kind, ip in (("uplink", "dummy", "192.0.2.1"), ("guard0", "wireguard", "192.0.2.2")):
        run("ip", "link", "add", name, "type", kind)
        run("ip", "addr", "add", ip + "/32", "dev", name)
        run("ip", "link", "set", name, "up")
    run("ip", "route", "add", "default", "dev", "uplink", "metric", "20")
    run("ip", "route", "add", "default", "dev", "guard0", "metric", "10")
    index, address, _ = agent.tunnel_route()
    run("ip", "route", "add", "192.168.1.1/32", "dev", "uplink")
    rules = agent.rules(False, "tcp:192.168.1.1:3000, udp:198.51.100.10:8443")
    rules = rules.replace("3000 accept", "3000 counter accept")
    rules = rules.replace("@lease accept", "@lease counter accept")
    rules = rules.replace("8443 accept", "8443 counter accept")
    run("nft", "-f", "-", data=rules)
    send("198.51.100.1")
    assert count() == 0
    agent.set_lease((index, address))
    send("198.51.100.1")
    assert count() == 1
    run("ip", "link", "set", "guard0", "down")
    send("198.51.100.1")
    send("198.51.100.10", 8444)
    assert count() == 1, "Fallback leaked"
    send("198.51.100.10", 8443)
    assert count() == 2
    connect_panel(3001)
    send("192.168.1.1", 3000)
    assert count() == 2, "Wrong panel port or protocol allowed"
    connect_panel(3000)
    assert count() == 3, "Panel unavailable under block"
    run("ip", "link", "set", "guard0", "up")
    run("ip", "route", "replace", "default", "dev", "guard0", "metric", "10")
    time.sleep(agent.LEASE + 1)
    send("198.51.100.1")
    assert count() == 3, "Expired permission reused"
    connect_panel(3000)
    assert count() == 4, "Panel unavailable after expiry"
    print("Kernel rules passed: default drop, approved path, fallback, exception, expiry")
    lifecycle()
    panel_exchange()


if __name__ == "__main__":
    main()
