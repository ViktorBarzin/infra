"""The London Flint's DPI shipper: `scripts/london-flint/london-netify.sh`.

The shipper reads what GL's DPI agent (netifyd) and dnsmasq report on the
router, trims each record to the fields netsec stores, and posts the lines in
batches to the netsec Vector in Sofia (docs/architecture/london-site.md,
"DPI").

These tests run the real script under busybox sh, the shell the router has,
with the real jq and stand-ins for `curl` and `logger` on PATH. The stand-ins
append what they were given to files, so nothing touches the network.
"""

from __future__ import annotations

import json
import os
import shutil
import socket
import stat
import subprocess
import threading
import time
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "london-netify.sh"
BUSYBOX = shutil.which("busybox")
JQ = shutil.which("jq")

pytestmark = pytest.mark.skipif(not (BUSYBOX and JQ), reason="needs busybox and jq")

FLOW = {
    "local_mac": "aa:aa:aa:aa:aa:01",
    "local_ip": "192.168.8.199",
    "local_port": 51000,
    "other_ip": "2a03:2880:f319:8d:face:b00c:0:2",
    "other_port": 443,
    "other_type": "remote",
    "ip_version": 6,
    "ip_protocol": 6,
    "local_origin": True,
    "detected_protocol_name": "HTTP/S",
    "detected_application_name": "netify.facebook",
    "host_server_name": "graph.facebook.com",
    "dns_host_name": "star.c10r.facebook.com",
    "ssl": {"client_sni": "graph.facebook.com", "client_ja4": "t13d1517h2_8daaf6152771_b0da82dd1658"},
    "risks": {"ndpi_risk_score": 10},
    "nfq": {"src_iface": "br-lan", "dst_iface": "eth1"},
    "first_seen_at": 1796426538991,
    "last_seen_at": 1796426538994,
    "digest": "a3b5b1fd0fc2c0ea",
    "digest_prev": ["8735b005cb9d0ef8", "a3b5b1fd0fc2c0ea"],
    "local_bytes": 79,
    "other_bytes": 111,
}
PURGE = {
    "digest": "a3b5b1fd0fc2c0ea",
    "digest_prev": ["8735b005cb9d0ef8", "a3b5b1fd0fc2c0ea"],
    "last_seen_at": 1796426599000,
    "total_bytes": 8529,
    "total_packets": 21,
    "total_local_bytes": 431,
    "total_other_bytes": 98,
}
AGGREGATE = {
    "log_time_end": 1796426126,
    "log_time_start": 1796426111,
    "stats": [
        {"application_id": "10327.netify.tp-link", "download": 125, "local_ip": "192.168.8.118",
         "local_mac": "aa:aa:aa:aa:aa:02", "packets": 3, "protocol_id": 196, "upload": 181},
        {"application_id": "0.netify.unclassified", "download": 4960, "local_ip": "10.0.20.103",
         "local_mac": "", "packets": 37, "protocol_id": 7, "upload": 11312},
    ],
}


def run(args: list[str], stdin: str, tmp_path: Path, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    full = {"PATH": f"{tmp_path / 'bin'}:{os.environ['PATH']}", "TMPDIR": str(tmp_path)}
    full.update(env or {})
    return subprocess.run([BUSYBOX, "sh", str(SCRIPT), *args], input=stdin, capture_output=True,
                          text=True, env=full, timeout=30, check=False)


@pytest.fixture
def stubs(tmp_path: Path) -> Path:
    """curl that saves each posted body and URL (exit code from CURL_EXIT), logger that records its message."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    curl = bin_dir / "curl"
    curl.write_text(
        "#!/bin/sh\n"
        'n=$(ls "$TMPDIR"/post.* 2>/dev/null | wc -l)\n'
        'for a in "$@"; do case "$a" in @*) cp "${a#@}" "$TMPDIR/post.$n";; http*) echo "$a" > "$TMPDIR/url.$n";; esac; done\n'
        'exit "${CURL_EXIT:-0}"\n'
    )
    logger = bin_dir / "logger"
    logger.write_text('#!/bin/sh\necho "$*" >> "$TMPDIR/logger.log"\n')
    for f in (curl, logger):
        f.chmod(f.stat().st_mode | stat.S_IEXEC)
    return tmp_path


def lines(out: str) -> list[dict[str, object]]:
    return [json.loads(line) for line in out.splitlines() if line]


def test_flows_keep_dpi_complete_and_purge_only(stubs: Path) -> None:
    # netifyd writes the records back to back with no separator.
    stream = "".join(json.dumps(r, separators=(",", ":")) for r in (
        {"type": "flow", "interface": "nfq0", "flow": FLOW},
        {"type": "flow_dpi_update", "interface": "nfq0", "flow": FLOW},
        {"type": "flow_dpi_complete", "interface": "nfq0", "flow": FLOW},
        {"type": "flow_purge", "interface": "nfq0", "reason": "closed", "flow": PURGE},
    ))
    res = run(["filter", "flows"], stream, stubs)
    assert res.returncode == 0, res.stderr
    flow, end = lines(res.stdout)
    assert flow == {
        "k": "flow", "ts": 1796426538991, "digest": "8735b005cb9d0ef8",
        "mac": "aa:aa:aa:aa:aa:01", "ip": "192.168.8.199", "port": 51000,
        "other_ip": "2a03:2880:f319:8d:face:b00c:0:2", "other_port": 443, "other_type": "remote",
        "ip_version": 6, "ip_protocol": 6, "origin": True,
        "proto": "HTTP/S", "app": "netify.facebook",
        "host": "graph.facebook.com", "dns_host": "star.c10r.facebook.com",
        "sni": "graph.facebook.com", "ja4": "t13d1517h2_8daaf6152771_b0da82dd1658",
        "risk": 10, "iface": "br-lan",
    }
    assert end == {
        "k": "end", "ts": 1796426599000, "digest": "8735b005cb9d0ef8", "reason": "closed",
        "total_bytes": 8529, "total_packets": 21, "local_bytes": 431, "other_bytes": 98,
    }


def test_flows_from_sofia_over_the_tunnel_are_dropped_with_their_end(stubs: Path) -> None:
    # Sofia reaches London devices over wgclient1 (the devvm's iOS rig, SSH,
    # scrapes). Those connections say nothing about London's own devices, and
    # their purge record names no interface, so the filter remembers them.
    tunnel = {**FLOW, "local_mac": "00:00:00:00:00:00", "local_ip": "10.0.10.10",
              "nfq": {"src_iface": "wgclient1", "dst_iface": "br-lan"},
              "digest_prev": ["5555555555555555", "6666666666666666"]}
    tunnel_end = {**PURGE, "digest_prev": ["5555555555555555", "6666666666666666"]}
    stream = "".join(json.dumps(r, separators=(",", ":")) for r in (
        {"type": "flow", "interface": "nfq0", "flow": tunnel},
        {"type": "flow_dpi_complete", "interface": "nfq0", "flow": FLOW},
        {"type": "flow_dpi_complete", "interface": "nfq0", "flow": tunnel},
        {"type": "flow_purge", "interface": "nfq0", "reason": "closed", "flow": tunnel_end},
        {"type": "flow_purge", "interface": "nfq0", "reason": "closed", "flow": PURGE},
    ))
    res = run(["filter", "flows"], stream, stubs)
    assert res.returncode == 0, res.stderr
    assert [(r["k"], r["digest"]) for r in lines(res.stdout)] == [
        ("flow", "8735b005cb9d0ef8"), ("end", "8735b005cb9d0ef8"),
    ]


def test_flow_without_tls_or_names_gets_empty_strings(stubs: Path) -> None:
    bare = {k: v for k, v in FLOW.items() if k not in ("ssl", "host_server_name", "dns_host_name", "risks", "nfq")}
    res = run(["filter", "flows"], json.dumps({"type": "flow_dpi_complete", "flow": bare}), stubs)
    (flow,) = lines(res.stdout)
    assert (flow["host"], flow["dns_host"], flow["sni"], flow["ja4"], flow["risk"], flow["iface"]) == ("", "", "", "", 0, "")


def test_apps_one_line_per_device_and_app(stubs: Path) -> None:
    res = run(["filter", "apps"], json.dumps(AGGREGATE) + json.dumps(AGGREGATE), stubs)
    assert res.returncode == 0, res.stderr
    rows = lines(res.stdout)
    assert len(rows) == 4
    assert rows[0] == {"ts": 1796426126, "mac": "aa:aa:aa:aa:aa:02", "ip": "192.168.8.118",
                       "app": "10327.netify.tp-link", "protocol_id": 196, "upload": 181,
                       "download": 125, "packets": 3}


def test_dns_keeps_lookups_and_answers_not_forwards(stubs: Path) -> None:
    log = (
        "Fri Dec  4 23:26:40 2026 [1796426800.974] daemon.info dnsmasq[28725]: 4748528 192.168.8.199/56108 query[A] example.com from 192.168.8.199\n"
        "Fri Dec  4 23:26:40 2026 [1796426800.975] daemon.info dnsmasq[28725]: 4748528 192.168.8.199/56108 forwarded example.com to 94.140.14.14\n"
        "Fri Dec  4 23:26:40 2026 [1796426800.990] daemon.info dnsmasq[28725]: 4748528 192.168.8.199/56108 reply example.com is 104.20.23.154\n"
        "Fri Dec  4 23:26:41 2026 [1796426801.001] daemon.info dnsmasq[28725]: 4748529 fe80::1%br-lan/5353 cached ads.example is 0.0.0.0\n"
        "Fri Dec  4 23:26:41 2026 [1796426801.002] daemon.info dnsmasq[28725]: 4748530 192.168.8.20/40000 reply error is SERVFAIL\n"
        "Fri Dec  4 23:26:41 2026 [1796426801.003] daemon.info dnsmasq[28725]: read /etc/hosts - 4 names\n"
    )
    res = run(["filter", "dns"], log, stubs)
    assert res.returncode == 0, res.stderr
    assert res.stdout.splitlines() == [
        "1796426800.974 4748528 192.168.8.199/56108 query[A] example.com from 192.168.8.199",
        "1796426800.990 4748528 192.168.8.199/56108 reply example.com is 104.20.23.154",
        "1796426801.001 4748529 fe80::1%br-lan/5353 cached ads.example is 0.0.0.0",
        "1796426801.002 4748530 192.168.8.20/40000 reply error is SERVFAIL",
    ]


def test_batch_posts_every_max_lines_and_the_rest_at_the_end(stubs: Path) -> None:
    res = run(["batch", "flows"], "a\nb\nc\n", stubs, {"BATCH_MAX": "2"})
    assert res.returncode == 0, res.stderr
    assert (stubs / "post.0").read_text() == "a\nb\n"
    assert (stubs / "post.1").read_text() == "c\n"
    assert (stubs / "url.0").read_text().strip() == "http://10.0.20.211:5141/london/flows"
    assert not (stubs / "logger.log").exists()


def test_batch_drops_lines_while_sofia_is_unreachable_and_logs_once(stubs: Path) -> None:
    res = run(["batch", "dns"], "a\nb\nc\nd\n", stubs, {"BATCH_MAX": "1", "CURL_EXIT": "7"})
    assert res.returncode == 0, res.stderr
    log = (stubs / "logger.log").read_text().splitlines()
    assert len(log) == 1
    assert "dns" in log[0] and "unreachable" in log[0]
    # Four posts were tried; none of the dropped lines piles up on the router.
    assert len(list(stubs.glob("post.*"))) == 4


def test_batch_logs_when_posts_work_again(stubs: Path) -> None:
    # curl fails while the file "fail" exists; the first post removes it.
    curl = stubs / "bin" / "curl"
    curl.write_text(
        "#!/bin/sh\n"
        'if [ -e "$TMPDIR/fail" ]; then rm "$TMPDIR/fail"; exit 7; fi\n'
        "exit 0\n"
    )
    (stubs / "fail").touch()
    res = run(["batch", "apps"], "a\nb\n", stubs, {"BATCH_MAX": "1"})
    assert res.returncode == 0, res.stderr
    log = (stubs / "logger.log").read_text().splitlines()
    assert len(log) == 2
    assert "unreachable" in log[0] and "1 lines dropped" in log[1]


class Netifyd:
    """A local socket in netifyd's place: sends `payload` to the first client, then holds or closes."""

    def __init__(self, payload: bytes, hold: bool) -> None:
        self.server = socket.create_server(("127.0.0.1", 0))
        self.port = self.server.getsockname()[1]
        self.payload, self.hold = payload, hold
        self.client: socket.socket | None = None
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self) -> None:
        conn, _ = self.server.accept()
        conn.sendall(self.payload)
        if self.hold:
            self.client = conn
        else:
            conn.close()

    def close(self) -> None:
        if self.client:
            self.client.close()
        self.server.close()


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # A zombie still answers kill 0, but it has exited.
    return Path(f"/proc/{pid}/stat").read_text().split()[2] != "Z"


def test_run_returns_when_the_socket_closes_and_posts_what_it_read(stubs: Path) -> None:
    # One aggregate, then netifyd "restarts" and closes the socket.
    netifyd = Netifyd(json.dumps(AGGREGATE).encode(), hold=False)
    try:
        res = run(["run", "apps"], "", stubs, {"BATCH_SECONDS": "0", "APPS_PORT": str(netifyd.port)})
    finally:
        netifyd.close()
    assert res.returncode == 0, res.stderr
    posted = [json.loads(line) for p in sorted(stubs.glob("post.*")) for line in p.read_text().splitlines()]
    assert [r["app"] for r in posted] == ["10327.netify.tp-link", "0.netify.unclassified"]
    assert (stubs / "url.0").read_text().strip() == "http://10.0.20.211:5141/london/apps"
    assert not (stubs / "london-netify.apps.d").exists()


def test_run_stops_every_stage_on_term(stubs: Path) -> None:
    # The socket stays open, as netifyd's does, so every stage keeps running.
    netifyd = Netifyd(b"", hold=True)
    env = {"PATH": f"{stubs / 'bin'}:{os.environ['PATH']}", "TMPDIR": str(stubs), "FLOWS_PORT": str(netifyd.port)}
    proc = subprocess.Popen([BUSYBOX, "sh", str(SCRIPT), "run", "flows"], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        kids: list[int] = []
        # Wait for the sleep holding the FIFO, nc, jq and awk to start.
        for _ in range(100):
            kids = [int(p) for p in subprocess.run(["pgrep", "-P", str(proc.pid)], capture_output=True,
                                                    text=True, check=False).stdout.split()]
            if len(kids) >= 4:
                break
            time.sleep(0.05)
        assert len(kids) >= 4
        proc.terminate()
        proc.wait(timeout=10)
        time.sleep(0.3)
        assert [k for k in kids if alive(k)] == []
        assert not (stubs / "london-netify.flows.d").exists()
    finally:
        if proc.poll() is None:
            proc.kill()
        netifyd.close()
