#!/usr/bin/env python3
"""Set the declared Technitium configuration on the primary and both replicas.

The technitium-config Job (stacks/technitium/modules/technitium/config.tf)
runs this once per change of its inputs, never on a timer. Replication itself
is Technitium's catalog zone: the primary lists every zone in the Catalog zone,
and each replica's Secondary Catalog zone creates, updates and deletes its
copies on its own. This script only sets what neither the catalog nor AXFR
carries:

  primary   the Catalog zone and its NOTIFY targets, catalog membership of
            every zone, the TSIG keys, the update policies, the SOA timers and
            apex NS of viktorbarzin.me, static records and empty reverse zones
  replicas  the Secondary Catalog zone, notifyAllowedNetworks, the TSIG keys,
            and the update ACL of the zones Kea writes

Each step reads first and writes only on a difference. Output: one line per
step, "<instance>: <subject>: ok|set|created|joined|note|FAILED ...". Exit 1
when any step failed. Usage: technitium_config.py <config.json>; secrets come
from the environment (TECH_USER, TECH_PASS and one variable per TSIG key).
"""

from __future__ import annotations

import ipaddress
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

# Zone types the catalog carries: a Primary becomes a Secondary on the
# replicas, a Forwarder a SecondaryForwarder.
MEMBER_TYPES = ("Primary", "Forwarder")


class ApiError(Exception):
    pass


class Instance:
    def __init__(self, name: str, url: str):
        self.name = name
        self.url = url.rstrip("/")
        self.token = ""
        self.failed = False

    def call(self, path: str, **params: str) -> dict:
        # POST keeps the token and the TSIG secrets out of URLs.
        if self.token:
            params["token"] = self.token
        req = urllib.request.Request(self.url + path, data=urllib.parse.urlencode(params).encode())
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                reply = json.load(r)
        except (OSError, ValueError) as e:
            raise ApiError(f"{path}: {e}") from None
        if reply.get("status") != "ok":
            raise ApiError(f"{path}: {reply.get('status')} {reply.get('errorMessage', '')}".strip())
        return reply.get("response", reply)

    def login(self, user: str, password: str, tries: int) -> None:
        for attempt in range(tries):
            try:
                self.token = self.call("/api/user/login", user=user, **{"pass": password})["token"]
                return
            except ApiError as e:
                if attempt + 1 == tries:
                    raise ApiError(f"login: {e}") from None
                time.sleep(5)

    def say(self, subject: str, result: str) -> None:
        print(f"{self.name}: {subject}: {result}", flush=True)

    def fail(self, subject: str, error: object) -> None:
        self.failed = True
        self.say(subject, f"FAILED {error}")

    def zones(self) -> dict[str, dict]:
        return {z["name"].lower(): z for z in self.call("/api/zones/list")["zones"] if not z.get("internal")}

    def options(self, zone: str) -> dict:
        return self.call("/api/zones/options/get", zone=zone)

    def records(self, zone: str, domain: str) -> list[dict]:
        return self.call("/api/zones/records/get", zone=zone, domain=domain)["records"]


def step(inst: Instance, subject: str, fn, *args) -> None:
    """Run one step; a failure is reported and the run goes on to the next step."""
    try:
        inst.say(subject, fn(inst, *args))
    except ApiError as e:
        inst.fail(subject, e)


# --- both kinds of instance ---------------------------------------------------


def tsig_keys(inst: Instance, want: list[tuple[str, str, str]]) -> str:
    # settings/set replaces the whole list, so the full declared list is sent.
    live = inst.call("/api/settings/get")["tsigKeys"]
    if sorted((k["keyName"], k["sharedSecret"], k["algorithmName"]) for k in live) == sorted(want):
        return "ok"
    inst.call("/api/settings/set", tsigKeys="|".join("|".join(k) for k in want))
    return f"set ({', '.join(sorted(k[0] for k in want))})"


# --- primary -------------------------------------------------------------------


def catalog_zone(inst: Instance, catalog: str, notify_targets: list[str]) -> str:
    zones = inst.zones()
    result = "ok"
    if catalog not in zones:
        inst.call("/api/zones/create", zone=catalog, type="Catalog")
        result = "created"
    elif zones[catalog]["type"] != "Catalog":
        raise ApiError(f"{catalog} exists as a {zones[catalog]['type']} zone")
    # Member zones take their zone transfer and NOTIFY settings from here.
    # Allow matches what every primary zone had before; the replicas'
    # members get the same through the Secondary Catalog zone.
    opts = inst.options(catalog)
    if (opts["zoneTransfer"], opts["notify"], sorted(opts["notifyNameServers"])) != (
            "Allow", "SpecifiedNameServers", sorted(notify_targets)):
        inst.call("/api/zones/options/set", zone=catalog, zoneTransfer="Allow", notify="SpecifiedNameServers",
                  notifyNameServers=",".join(notify_targets))
        if result == "ok":
            result = f"set (zone transfer Allow, notify {','.join(notify_targets)})"
    return result


def ensure_zone(inst: Instance, zone: str, catalog: str) -> str:
    if zone in inst.zones():
        return "ok"
    inst.call("/api/zones/create", zone=zone, type="Primary", catalog=catalog)
    return "created"


def join_catalog(inst: Instance, catalog: str) -> None:
    """Every Primary and Forwarder zone is a catalog member, whoever created it."""
    for name, z in sorted(inst.zones().items()):
        if name == catalog or z["type"] not in MEMBER_TYPES:
            continue
        subject = f"{name}: catalog"
        current = z.get("catalog")
        if current == catalog:
            inst.say(subject, "ok")
        elif current:
            inst.fail(subject, f"member of another catalog, {current}")
        else:
            try:
                # Without the overrides the member uses the catalog's zone
                # transfer and NOTIFY settings.
                inst.call("/api/zones/options/set", zone=name, catalog=catalog, overrideCatalogQueryAccess="false",
                          overrideCatalogZoneTransfer="false", overrideCatalogNotify="false")
                inst.say(subject, "joined")
            except ApiError as e:
                inst.fail(subject, e)


def soa_timers(inst: Instance, soa: dict) -> str:
    zone = soa["zone"]
    rec = next(r for r in inst.records(zone, zone) if r["type"] == "SOA")
    d = rec["rData"]
    if (d["refresh"], d["retry"], d["minimum"]) == (soa["refresh"], soa["retry"], soa["minimum"]):
        return "ok"
    # Technitium sets the new serial itself (old + 1, or the date scheme), so
    # passing the current one never moves it backwards.
    inst.call("/api/zones/records/update", zone=zone, domain=zone, type="SOA", ttl=str(rec["ttl"]),
              primaryNameServer=d["primaryNameServer"], responsiblePerson=d["responsiblePerson"],
              serial=str(d["serial"]), refresh=str(soa["refresh"]), retry=str(soa["retry"]),
              expire=str(d["expire"]), minimum=str(soa["minimum"]),
              useSerialDateScheme=str(d.get("useSerialDateScheme", False)).lower())
    return f"set ({soa['refresh']}/{soa['retry']}/{soa['minimum']})"


def apex_ns(inst: Instance, apex: dict) -> str:
    # internal-view-sync reads viktorbarzin.me by AXFR, and dnspython rejects
    # a transferred zone without enabled NS records at its apex.
    zone = apex["zone"]
    live = {r["rData"]["nameServer"]: r["disabled"] for r in inst.records(zone, zone) if r["type"] == "NS"}
    if live and not any(live.values()):
        return "ok"
    for ns in apex["names"]:
        if ns in live:
            inst.call("/api/zones/records/update", zone=zone, domain=zone, type="NS", nameServer=ns,
                      newNameServer=ns, disable="false")
        else:
            inst.call("/api/zones/records/add", zone=zone, domain=zone, type="NS", nameServer=ns, ttl="86400")
    return f"set ({' '.join(apex['names'])} enabled)"


def policy_rows(policies: list[list[str]]) -> list[tuple[str, str, str]]:
    return sorted((k, d, ",".join(sorted(t.split(",")))) for k, d, t in policies)


def primary_updates(inst: Instance, zone: str, policies: list[list[str]], acl: list[str]) -> str:
    opts = inst.options(zone)
    live = policy_rows([[p["tsigKeyName"], p["domain"], ",".join(p["allowedTypes"])]
                        for p in opts["updateSecurityPolicies"]])
    if (opts["update"], opts["updateNetworkACL"], live) == ("UseSpecifiedNetworkACL", acl, policy_rows(policies)):
        return "ok"
    inst.call("/api/zones/options/set", zone=zone, update="UseSpecifiedNetworkACL", updateNetworkACL=",".join(acl),
              updateSecurityPolicies="|".join("|".join(p) for p in policies))
    return "set"


def a_record(inst: Instance, zone: str, name: str, ip: str) -> str:
    fqdn = f"{name}.{zone}"
    recs = inst.records(zone, fqdn)
    live = [r["rData"]["ipAddress"] for r in recs if r["type"] == "A"]
    if live == [ip]:
        return "ok"
    # A CNAME or another A would shadow or join the declared address.
    for r in recs:
        if r["type"] == "CNAME":
            inst.call("/api/zones/records/delete", zone=zone, domain=fqdn, type="CNAME", cname=r["rData"]["cname"])
        elif r["type"] == "A":
            inst.call("/api/zones/records/delete", zone=zone, domain=fqdn, type="A", ipAddress=r["rData"]["ipAddress"])
    inst.call("/api/zones/records/add", zone=zone, domain=fqdn, type="A", ipAddress=ip, ttl="300")
    return f"set (was {','.join(live) or 'absent'})"


def ptr_record(inst: Instance, ip: str, target: str, catalog: str) -> str:
    octets = ip.split(".")
    rev = ".".join(reversed(octets[:3])) + ".in-addr.arpa"
    owner = f"{octets[3]}.{rev}"
    created = ensure_zone(inst, rev, catalog) == "created"
    live = [r["rData"]["ptrName"] for r in inst.records(rev, owner) if r["type"] == "PTR"]
    if live == [target]:
        return "ok"
    inst.call("/api/zones/records/add", zone=rev, domain=owner, type="PTR", ptrName=target, overwrite="true",
              ttl="3600")
    return f"set ({owner} -> {target}{', zone created' if created else ''})"


def configure_primary(inst: Instance, cfg: dict, keys: list[tuple[str, str, str]]) -> None:
    catalog = cfg["catalog"]
    step(inst, "tsig keys", tsig_keys, keys)
    step(inst, f"{catalog}: catalog zone", catalog_zone, catalog, cfg["notify_targets"])
    for zone in cfg["empty_zones"]:
        step(inst, f"{zone}: empty zone", ensure_zone, zone, catalog)
    for ip, target in sorted(cfg["ptr_records"].items()):
        step(inst, f"PTR {ip}", ptr_record, ip, target, catalog)
    try:
        join_catalog(inst, catalog)
    except ApiError as e:
        inst.fail("catalog membership", e)
    step(inst, f"{cfg['soa']['zone']}: SOA timers", soa_timers, cfg["soa"])
    step(inst, f"{cfg['apex_ns']['zone']}: apex NS", apex_ns, cfg["apex_ns"])
    acl = cfg["kea_sources"] + [cfg["pod_cidr"]]
    for zone, policies in sorted(cfg["update_zones"].items()):
        step(inst, f"{zone}: updates", primary_updates, zone, policies, acl)
    for rec in cfg["a_records"]:
        step(inst, f"{rec['name']}.{rec['zone']}: A", a_record, rec["zone"], rec["name"], rec["ip"])


# --- replicas ------------------------------------------------------------------


def notify_allowed(inst: Instance, cidr: str) -> str:
    # A replica checks a NOTIFY's source against the primary's address (the
    # technitium-primary ClusterIP), but the primary sends from its pod IP.
    live = inst.call("/api/settings/get")["notifyAllowedNetworks"]
    if live == [cidr]:
        return "ok"
    inst.call("/api/settings/set", notifyAllowedNetworks=cidr)
    return f"set (was {live})"


def secondary_catalog(inst: Instance, catalog: str, primary: str) -> str:
    zones = inst.zones()
    if catalog not in zones:
        inst.call("/api/zones/create", zone=catalog, type="SecondaryCatalog", primaryNameServerAddresses=primary)
        return "created"
    if zones[catalog]["type"] != "SecondaryCatalog":
        raise ApiError(f"{catalog} exists as a {zones[catalog]['type']} zone")
    # Never delete and recreate this zone to fix it: deleting a Secondary
    # Catalog zone deletes every zone it provisioned.
    live = inst.options(catalog)["primaryNameServerAddresses"]
    if live == [primary]:
        return "ok"
    inst.call("/api/zones/options/set", zone=catalog, primaryNameServerAddresses=primary)
    return f"set (primary {primary}, was {live})"


def replica_members(inst: Instance, catalog: str, members: dict[str, str], wait: int) -> dict[str, dict]:
    """Wait until the catalog has provisioned every member, then report the rest."""
    deadline = time.time() + wait
    while True:
        zones = inst.zones()
        missing = sorted(m for m in members if m not in zones)
        if not missing or time.time() > deadline:
            break
        time.sleep(2)
    for name in missing:
        inst.fail(f"{name}: catalog member", "not on this replica yet")
    for name, z in sorted(zones.items()):
        if name == catalog or name not in members:
            continue
        if z.get("catalog") != catalog:
            # A zone made before the catalog (technitium-zone-sync) or by hand.
            # It keeps answering and following the primary, but it does not
            # leave when the primary deletes it. Adopting it means deleting it
            # here and resyncing the catalog: docs/architecture/dns.md.
            inst.say(name, f"note: a {z['type']} zone outside {catalog}")
    return zones


def replica_updates(inst: Instance, zone: str, acl: list[str]) -> str:
    # Kea sends to the LB, so its updates can land here; a replica checks the
    # signature with its own copy of the key and forwards to the primary. A
    # zone the catalog (re)creates starts at update=Deny.
    opts = inst.options(zone)
    if (opts["update"], opts["updateNetworkACL"]) == ("UseSpecifiedNetworkACL", acl):
        return "ok"
    inst.call("/api/zones/options/set", zone=zone, update="UseSpecifiedNetworkACL", updateNetworkACL=",".join(acl))
    return "set"


def configure_replica(inst: Instance, cfg: dict, keys: list[tuple[str, str, str]], members: dict[str, str]) -> None:
    catalog = cfg["catalog"]
    step(inst, "tsig keys", tsig_keys, keys)
    step(inst, "notifyAllowedNetworks", notify_allowed, cfg["pod_cidr"])
    step(inst, f"{catalog}: secondary catalog zone", secondary_catalog, catalog, cfg["primary"]["address"])
    try:
        zones = replica_members(inst, catalog, members, int(os.environ.get("TECHNITIUM_MEMBER_WAIT", "120")))
    except ApiError as e:
        inst.fail("catalog members", e)
        return
    kea = [z for z, policies in sorted(cfg["update_zones"].items()) if any(p[0] == "kea-ddns" for p in policies)]
    for zone in kea:
        if zone in zones:
            step(inst, f"{zone}: updates", replica_updates, zone, cfg["kea_sources"])


def main() -> int:
    cfg = json.load(open(sys.argv[1]))
    ipaddress.ip_network(cfg["pod_cidr"])
    keys = [(name, os.environ[var], "hmac-sha256") for name, var in sorted(cfg["tsig_keys"].items())]
    user, password = os.environ["TECH_USER"], os.environ["TECH_PASS"]
    tries = int(os.environ.get("TECHNITIUM_LOGIN_TRIES", "36"))

    primary = Instance(cfg["primary"]["name"], cfg["primary"]["url"])
    replicas = [Instance(r["name"], r["url"]) for r in cfg["replicas"]]
    members: dict[str, str] = {}
    for inst in [primary, *replicas]:
        try:
            inst.login(user, password, tries)
        except ApiError as e:
            inst.fail("login", e)
            continue
        if inst is primary:
            configure_primary(inst, cfg, keys)
            try:
                members = {n: z["type"] for n, z in inst.zones().items()
                           if z.get("catalog") == cfg["catalog"] and not z.get("disabled")}
            except ApiError as e:
                inst.fail("catalog members", e)
        else:
            configure_replica(inst, cfg, keys, members)
        try:
            inst.call("/api/user/logout")
        except ApiError:
            pass

    failed = [i.name for i in (primary, *replicas) if i.failed]
    print(f"technitium-config: {'FAILED on ' + ', '.join(failed) if failed else 'done'}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
