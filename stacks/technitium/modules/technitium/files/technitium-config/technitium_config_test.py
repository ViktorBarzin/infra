"""Tests for technitium_config.py against a real Technitium primary and replica.

Run: python3 -m pytest stacks/technitium/modules/technitium/files/technitium-config -q

Starts two containers of the production image (the tag in ha.tf) on their own
docker network and runs the script the way the technitium-config Job does. The
tests are skipped when docker or the image is not available.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

import pytest

HERE = Path(__file__).parent
SCRIPT = HERE / "technitium_config.py"
IMAGE = re.search(r"technitium/dns-server:[0-9.]+", (HERE.parent.parent / "ha.tf").read_text()).group(0)
CATALOG = "catalog.invalid"
PASSWORD = "test-admin-password"
# 32 random bytes, base64, like the real keys.
SECRETS = {
    "TSIG_KEA_DDNS": "q2Vz3mJ1QvS0d0x7mQ4cS8bq0l3n5bE1wq9H8w4u1aA=",
    "TSIG_EXTERNAL_DNS": "Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyYmE=",
    "TSIG_INTERNAL_VIEW": "aW50ZXJuYWx2aWV3aW50ZXJuYWx2aWV3aW50ZXJuYWw=",
}
WRITE = re.compile(r": (set|created|joined)\b")


def docker_ok() -> bool:
    if shutil.which("docker") is None:
        return False
    return subprocess.run(["docker", "image", "inspect", IMAGE], capture_output=True).returncode == 0


pytestmark = pytest.mark.skipif(not docker_ok(), reason=f"docker or {IMAGE} not available")


def docker(*args: str, check: bool = True) -> str:
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check).stdout.strip()


class Api:
    def __init__(self, url: str):
        self.url = url
        self.token = ""
        for _ in range(60):
            try:
                self.token = self.call("/api/user/login", user="admin", **{"pass": PASSWORD})["token"]
                return
            except OSError:
                time.sleep(1)
        raise RuntimeError(f"no Technitium API at {url}")

    def call(self, path: str, **params: str) -> dict:
        if self.token:
            params["token"] = self.token
        body = urllib.parse.urlencode(params).encode()
        with urllib.request.urlopen(urllib.request.Request(self.url + path, data=body), timeout=10) as r:
            reply = json.load(r)
        assert reply["status"] == "ok", (path, reply)
        # login answers with the token at the top level, every other call
        # under "response".
        return reply.get("response", reply)

    def zones(self) -> dict[str, dict]:
        return {z["name"]: z for z in self.call("/api/zones/list")["zones"]}

    def options(self, zone: str) -> dict:
        return self.call("/api/zones/options/get", zone=zone)

    def records(self, zone: str, domain: str) -> list[dict]:
        return self.call("/api/zones/records/get", zone=zone, domain=domain)["records"]

    def settings(self) -> dict:
        return self.call("/api/settings/get")


def wait_for(what: str, check, seconds: int = 45):
    deadline = time.time() + seconds
    while True:
        try:
            if check():
                return
        except (AssertionError, KeyError, OSError):
            pass
        if time.time() > deadline:
            raise AssertionError(f"timed out waiting for {what}")
        time.sleep(1)


@pytest.fixture(scope="module")
def lab(tmp_path_factory):
    tag = uuid.uuid4().hex[:8]
    net = f"tcfg-{tag}"
    names = {"primary": f"tcfg-p-{tag}", "secondary": f"tcfg-s-{tag}"}
    docker("network", "create", net)
    try:
        for name in names.values():
            docker("run", "-d", "--name", name, "--network", net, "-e", f"DNS_SERVER_ADMIN_PASSWORD={PASSWORD}",
                   "-p", "127.0.0.1::5380", IMAGE)
        url = {k: "http://" + docker("port", n, "5380/tcp").splitlines()[0] for k, n in names.items()}
        ip = {k: docker("inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", n)
              for k, n in names.items()}
        subnet = docker("network", "inspect", "-f", "{{(index .IPAM.Config 0).Subnet}}", net)
        primary, secondary = Api(url["primary"]), Api(url["secondary"])

        # The primary as it was before the catalog: zones made by hand and by
        # jobs, none of them in a catalog, the apex NS disabled, old SOA timers.
        primary.call("/api/zones/create", zone="viktorbarzin.lan", type="Primary")
        primary.call("/api/zones/records/add", zone="viktorbarzin.lan", domain="idrac.viktorbarzin.lan",
                     type="A", ipAddress="192.168.1.4")
        primary.call("/api/zones/create", zone="viktorbarzin.me", type="Primary")
        for rec in primary.records("viktorbarzin.me", "viktorbarzin.me"):
            if rec["type"] == "NS":
                primary.call("/api/zones/records/update", zone="viktorbarzin.me", domain="viktorbarzin.me",
                             type="NS", nameServer=rec["rData"]["nameServer"],
                             newNameServer=rec["rData"]["nameServer"], disable="true")
        primary.call("/api/zones/create", zone="fwd.test", type="Forwarder", forwarder="this-server",
                     dnssecValidation="false")
        # A replica zone made by the old technitium-zone-sync: a plain
        # Secondary the catalog does not own.
        primary.call("/api/zones/create", zone="old.test", type="Primary")
        primary.call("/api/zones/options/set", zone="old.test", zoneTransfer="Allow")
        secondary.call("/api/zones/create", zone="old.test", type="Secondary",
                       primaryNameServerAddresses=ip["primary"])

        config = {
            "catalog": CATALOG,
            "primary": {"name": "primary", "url": url["primary"], "address": ip["primary"]},
            "replicas": [{"name": "secondary", "url": url["secondary"]}],
            "notify_targets": [ip["secondary"]],
            "pod_cidr": subnet,
            "kea_sources": ["10.0.20.1", "10.0.10.1"],
            "tsig_keys": {"kea-ddns": "TSIG_KEA_DDNS", "external-dns": "TSIG_EXTERNAL_DNS",
                          "internal-view": "TSIG_INTERNAL_VIEW"},
            "update_zones": {
                "viktorbarzin.lan": [["kea-ddns", "*.viktorbarzin.lan", "ANY"],
                                     ["external-dns", "*.viktorbarzin.lan", "A,AAAA,CNAME,TXT"]],
                "viktorbarzin.me": [["internal-view", "viktorbarzin.me", "ANY"],
                                    ["internal-view", "*.viktorbarzin.me", "ANY"]],
            },
            "soa": {"zone": "viktorbarzin.me", "refresh": 300, "retry": 60, "minimum": 300},
            "apex_ns": {"zone": "viktorbarzin.me", "names": ["ns1.viktorbarzin.me", "ns2.viktorbarzin.me"]},
            "a_records": [{"zone": "viktorbarzin.lan", "name": "mladost3", "ip": "10.3.2.7"},
                          {"zone": "viktorbarzin.lan", "name": "ingress", "ip": "10.0.20.203"}],
            "ptr_records": {"192.168.3.1": "mladost3-openwrt.viktorbarzin.lan"},
            "empty_zones": ["10.in-addr.arpa"],
        }
        cfg = tmp_path_factory.mktemp("cfg") / "config.json"
        cfg.write_text(json.dumps(config))
        yield {"primary": primary, "secondary": secondary, "config": cfg, "subnet": subnet, "ip": ip}
    finally:
        for name in names.values():
            docker("rm", "-f", name, check=False)
        docker("network", "rm", net, check=False)


def run(lab) -> subprocess.CompletedProcess[str]:
    env = {**os.environ, **SECRETS, "TECH_USER": "admin", "TECH_PASS": PASSWORD}
    return subprocess.run([sys.executable, str(SCRIPT), str(lab["config"])], env=env, capture_output=True,
                          text=True, timeout=300)


def test_first_run_sets_up_the_catalog_and_every_instance(lab):
    p, s = lab["primary"], lab["secondary"]
    out = run(lab)
    print(out.stdout, out.stderr)
    assert out.returncode == 0

    # The primary: one Catalog zone that NOTIFYs the replicas, and every zone
    # in it, including the ones that existed before it and a Forwarder.
    zones = p.zones()
    assert zones[CATALOG]["type"] == "Catalog"
    cat = p.options(CATALOG)
    assert (cat["zoneTransfer"], cat["notify"], cat["notifyNameServers"]) == (
        "Allow", "SpecifiedNameServers", [lab["ip"]["secondary"]])
    for name in ("viktorbarzin.lan", "viktorbarzin.me", "fwd.test", "old.test", "10.in-addr.arpa",
                 "3.168.192.in-addr.arpa"):
        assert zones[name]["catalog"] == CATALOG, name
        opts = p.options(name)
        assert not (opts["overrideCatalogZoneTransfer"] or opts["overrideCatalogNotify"]), name

    soa = next(r for r in p.records("viktorbarzin.me", "viktorbarzin.me") if r["type"] == "SOA")["rData"]
    assert (soa["refresh"], soa["retry"], soa["minimum"]) == (300, 60, 300)
    ns = [r for r in p.records("viktorbarzin.me", "viktorbarzin.me") if r["type"] == "NS"]
    assert ns and not any(r["disabled"] for r in ns)
    for host, ip in (("mladost3", "10.3.2.7"), ("ingress", "10.0.20.203")):
        got = [r["rData"]["ipAddress"] for r in p.records("viktorbarzin.lan", f"{host}.viktorbarzin.lan")
               if r["type"] == "A"]
        assert got == [ip], host
    ptr = p.records("3.168.192.in-addr.arpa", "1.3.168.192.in-addr.arpa")
    assert [r["rData"]["ptrName"] for r in ptr if r["type"] == "PTR"] == ["mladost3-openwrt.viktorbarzin.lan"]

    keys = sorted((k["keyName"], k["sharedSecret"]) for k in p.settings()["tsigKeys"])
    assert keys == sorted([("kea-ddns", SECRETS["TSIG_KEA_DDNS"]), ("external-dns", SECRETS["TSIG_EXTERNAL_DNS"]),
                           ("internal-view", SECRETS["TSIG_INTERNAL_VIEW"])])
    lan_opts = p.options("viktorbarzin.lan")
    assert lan_opts["update"] == "UseSpecifiedNetworkACL"
    assert lan_opts["updateNetworkACL"] == ["10.0.20.1", "10.0.10.1", lab["subnet"]]
    assert sorted((x["tsigKeyName"], x["domain"], ",".join(x["allowedTypes"]))
                  for x in lan_opts["updateSecurityPolicies"]) == [
        ("external-dns", "*.viktorbarzin.lan", "A,AAAA,CNAME,TXT"), ("kea-ddns", "*.viktorbarzin.lan", "ANY")]

    # The replica: a Secondary Catalog zone that provisions the members by
    # type, so a Forwarder becomes a SecondaryForwarder (infra#169).
    assert s.settings()["notifyAllowedNetworks"] == [lab["subnet"]]
    assert sorted(k["keyName"] for k in s.settings()["tsigKeys"]) == ["external-dns", "internal-view", "kea-ddns"]
    rz = s.zones()
    assert rz[CATALOG]["type"] == "SecondaryCatalog"
    assert (rz["viktorbarzin.lan"]["type"], rz["viktorbarzin.lan"]["catalog"]) == ("Secondary", CATALOG)
    assert (rz["fwd.test"]["type"], rz["fwd.test"]["catalog"]) == ("SecondaryForwarder", CATALOG)
    assert [r["rData"]["ipAddress"] for r in s.records("viktorbarzin.lan", "idrac.viktorbarzin.lan")
            if r["type"] == "A"] == ["192.168.1.4"]
    # Only the zones Kea writes take updates on a replica.
    ropts = s.options("viktorbarzin.lan")
    assert (ropts["update"], ropts["updateNetworkACL"]) == ("UseSpecifiedNetworkACL", ["10.0.20.1", "10.0.10.1"])
    assert s.options("viktorbarzin.me")["update"] == "Deny"
    # The zone the old zone-sync made stays, and the run says it is not the
    # catalog's.
    assert rz["old.test"]["catalog"] is None
    assert re.search(r"secondary: old\.test: note", out.stdout)


def test_a_change_on_the_primary_reaches_the_replica_by_notify(lab):
    p, s = lab["primary"], lab["secondary"]
    p.call("/api/zones/records/add", zone="viktorbarzin.lan", domain="new.viktorbarzin.lan", type="A",
           ipAddress="192.0.2.7")
    wait_for("the new record on the replica",
             lambda: any(r["type"] == "A" for r in s.records("viktorbarzin.lan", "new.viktorbarzin.lan")))


def test_a_zone_created_in_the_catalog_reaches_the_replica_and_leaves_with_it(lab):
    p, s = lab["primary"], lab["secondary"]
    p.call("/api/zones/create", zone="later.test", type="Primary", catalog=CATALOG)
    wait_for("later.test on the replica", lambda: s.zones()["later.test"]["catalog"] == CATALOG)
    p.call("/api/zones/delete", zone="later.test")
    wait_for("later.test gone from the replica", lambda: "later.test" not in s.zones())


def test_a_second_run_writes_nothing(lab):
    out = run(lab)
    print(out.stdout, out.stderr)
    assert out.returncode == 0
    assert not WRITE.search(out.stdout), out.stdout


def test_a_run_puts_back_what_changed(lab):
    p, s = lab["primary"], lab["secondary"]
    s.call("/api/settings/set", notifyAllowedNetworks="false")
    s.call("/api/zones/options/set", zone="viktorbarzin.lan", update="Deny")
    p.call("/api/zones/options/set", zone=CATALOG, notify="None")
    p.call("/api/zones/create", zone="handmade.test", type="Primary")
    out = run(lab)
    print(out.stdout, out.stderr)
    assert out.returncode == 0
    assert s.settings()["notifyAllowedNetworks"] == [lab["subnet"]]
    assert s.options("viktorbarzin.lan")["update"] == "UseSpecifiedNetworkACL"
    assert p.options(CATALOG)["notify"] == "SpecifiedNameServers"
    assert p.zones()["handmade.test"]["catalog"] == CATALOG
    wait_for("handmade.test on the replica", lambda: s.zones()["handmade.test"]["catalog"] == CATALOG)


def test_a_wrong_login_fails_the_run(lab):
    env = {**os.environ, **SECRETS, "TECH_USER": "admin", "TECH_PASS": "wrong", "TECHNITIUM_LOGIN_TRIES": "1"}
    out = subprocess.run([sys.executable, str(SCRIPT), str(lab["config"])], env=env, capture_output=True,
                         text=True, timeout=120)
    assert out.returncode == 1
    assert SECRETS["TSIG_KEA_DDNS"] not in out.stdout + out.stderr
