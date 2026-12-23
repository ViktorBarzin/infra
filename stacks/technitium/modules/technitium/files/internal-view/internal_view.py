"""Derive the Internal view of viktorbarzin.me from the Public view (ADR-0047).

The Public view is the Cloudflare zone. The Internal view is the Technitium
zone that the homelab's own clients use. It holds the same names; only the
addresses change, by the Address rule and the Overrides:

- The cluster tunnel is the target of the apex's proxied CNAME. A proxied
  record that points at it, and an A record that holds the WAN IPv4, become
  an A record to internal Traefik.
- An AAAA record that holds the WAN IPv6 is dropped: the LAN path is IPv4.
- A name Cloudflare serves off the cluster (a proxied CNAME to another
  tunnel, or a host of a Worker route) gets its public A answer.
- An Override gives a name a fixed IPv4 address, or "public" to keep the
  public answer.
- Every other record is copied, without Cloudflare's metadata.
"""

from collections.abc import Callable, Mapping
from dataclasses import dataclass

from octodns.processor.base import BaseProcessor
from octodns.record import Record
from octodns.zone import Zone

ADDRESS_TYPES = {"A", "AAAA", "CNAME", "ALIAS"}
PUBLIC = "public"
PUBLIC_ANSWER_TTL = 300


class ViewError(Exception):
    """The Public view cannot be mapped safely; the run changes nothing."""


@dataclass(frozen=True)
class Rules:
    traefik_ip: str
    wan_ipv4: str
    wan_ipv6: str
    # Relative name -> IPv4 address, or PUBLIC.
    overrides: Mapping[str, str]


def _is_proxied(record: Record) -> bool:
    return bool(record.octodns.get("cloudflare", {}).get("proxied"))


def _target(record: Record) -> str | None:
    if record._type in ("CNAME", "ALIAS"):
        return str(record.value)
    return None


def _copy(record: Record, zone: Zone) -> Record:
    """A copy of the record in zone, without Cloudflare's metadata."""
    data = record.data
    data["type"] = record._type
    data.pop("octodns", None)
    return Record.new(zone, record.name, data)


def _a(zone: Zone, name: str, ttl: int, values: list[str]) -> Record:
    return Record.new(zone, name, {"type": "A", "ttl": ttl, "values": values})


def derive_internal_view(
    public: Zone,
    rules: Rules,
    worker_hosts: set[str],
    resolve_public_a: Callable[[str], list[str]],
) -> Zone:
    """Return the Internal view for the Public view in public.

    worker_hosts are the relative names of Worker routes that are not served
    by the cluster. resolve_public_a returns the public A answer for a FQDN.
    """
    by_name: dict[str, list[Record]] = {}
    for record in public.records:
        by_name.setdefault(record.name, []).append(record)

    apex_target = next(
        (_target(r) for r in by_name.get("", []) if _is_proxied(r) and _target(r)),
        None,
    )
    if not apex_target or not apex_target.endswith(".cfargotunnel.com."):
        raise ViewError(
            "the apex is not a proxied CNAME to a tunnel, so the cluster "
            "tunnel is unknown"
        )

    internal = Zone(public.name, public.sub_zones)
    names = set(by_name) | set(rules.overrides) | worker_hosts

    for name in sorted(names):
        records = by_name.get(name, [])
        # A name without records rides the wildcard; its TTL comes from it.
        address_ttl = min(
            (r.ttl for r in records if r._type in ADDRESS_TYPES),
            default=next(
                (r.ttl for r in by_name.get("*", []) if r._type in ADDRESS_TYPES),
                PUBLIC_ANSWER_TTL,
            ),
        )
        others = [r for r in records if r._type not in ADDRESS_TYPES]
        addresses = [r for r in records if r._type in ADDRESS_TYPES]

        override = rules.overrides.get(name)
        off_cluster = name in worker_hosts or any(
            _is_proxied(r)
            and (_target(r) or "").endswith(".cfargotunnel.com.")
            and _target(r) != apex_target
            for r in addresses
        )

        new: list[Record] = [_copy(r, internal) for r in others]
        if override == PUBLIC:
            new += [_copy(r, internal) for r in addresses]
        elif override is not None:
            new.append(_a(internal, name, address_ttl, [override]))
        elif off_cluster:
            fqdn = f"{name}.{public.name}" if name else public.name
            values = resolve_public_a(fqdn)
            if not values:
                raise ViewError(f"no public A answer for off-cluster name {fqdn}")
            new.append(_a(internal, name, PUBLIC_ANSWER_TTL, sorted(values)))
        else:
            new += _map_addresses(internal, addresses, apex_target, rules)

        for record in new:
            internal.add_record(record, replace=True)

    return internal


def _map_addresses(
    zone: Zone, addresses: list[Record], apex_target: str, rules: Rules
) -> list[Record]:
    out: list[Record] = []
    to_traefik_ttl: int | None = None
    kept_a: list[str] = []
    kept_a_ttl = 0
    for r in addresses:
        if _target(r) == apex_target:
            to_traefik_ttl = r.ttl
        elif r._type == "A":
            for value in r.values:
                if str(value) == rules.wan_ipv4:
                    to_traefik_ttl = r.ttl
                else:
                    kept_a.append(str(value))
                    kept_a_ttl = r.ttl
        elif r._type == "AAAA":
            kept = [str(v) for v in r.values if str(v) != rules.wan_ipv6]
            if kept:
                data = {"type": "AAAA", "ttl": r.ttl, "values": kept}
                out.append(Record.new(zone, r.name, data))
        else:
            # A CNAME that is not the cluster tunnel, such as *.pages.dev.
            out.append(_copy(r, zone))
    name = addresses[0].name if addresses else ""
    if to_traefik_ttl is not None:
        kept_a.append(rules.traefik_ip)
        kept_a_ttl = to_traefik_ttl
    if kept_a:
        out.append(_a(zone, name, kept_a_ttl, sorted(set(kept_a))))
    return out


class InternalView(BaseProcessor):
    """octoDNS processor: replaces the desired zone with its Internal view.

    Cloudflare Worker routes and public answers are read here, at run time,
    so the pure mapping above stays testable without the network.
    """

    def __init__(
        self,
        id: str,
        traefik_ip: str,
        wan_ipv4: str,
        wan_ipv6: str,
        overrides: Mapping[str, str],
        zone_id: str,
        token_env: str,
        cluster_worker_scripts: list[str],
        resolver: str = "1.1.1.1",
    ):
        super().__init__(id)
        for name, value in overrides.items():
            if value != PUBLIC and value.count(".") != 3:
                raise ViewError(f"override {name}: {value} is not IPv4 or 'public'")
        self.rules = Rules(traefik_ip, wan_ipv4, wan_ipv6, dict(overrides))
        self.zone_id = zone_id
        self.token_env = token_env
        self.cluster_worker_scripts = set(cluster_worker_scripts)
        self.resolver = resolver

    def process_source_zone(self, desired, sources, lenient=False):
        internal = derive_internal_view(
            desired,
            self.rules,
            self._worker_hosts(desired.name),
            self._resolve_public_a,
        )
        for record in list(desired.records):
            desired.remove_record(record)
        for record in internal.records:
            desired.add_record(record, lenient=self.lenient or lenient)
        return desired

    def _worker_hosts(self, zone_name: str) -> set[str]:
        import os

        import requests

        resp = requests.get(
            f"https://api.cloudflare.com/client/v4/zones/{self.zone_id}/workers/routes",
            headers={"Authorization": f"Bearer {os.environ[self.token_env]}"},
            timeout=15,
        )
        resp.raise_for_status()
        return worker_hosts_from_routes(
            resp.json()["result"], zone_name, self.cluster_worker_scripts
        )

    def _resolve_public_a(self, fqdn: str) -> list[str]:
        import dns.resolver

        r = dns.resolver.Resolver(configure=False)
        r.nameservers = [self.resolver]
        try:
            return [a.to_text() for a in r.resolve(fqdn, "A")]
        except dns.resolver.NXDOMAIN:
            return []


def worker_hosts_from_routes(
    routes: list[dict], zone_name: str, cluster_scripts: set[str]
) -> set[str]:
    """Relative names of exact-host Worker routes whose script is off-cluster.

    A route without a script is a bypass: no Worker runs on it and Cloudflare
    proxies to the host's own origin, so it says nothing about where the host
    is served.
    """
    suffix = "." + zone_name.rstrip(".")
    hosts = set()
    for route in routes:
        script = route.get("script")
        if not script or script in cluster_scripts:
            continue
        host = route["pattern"].split("/", 1)[0]
        if "*" in host or not host.endswith(suffix):
            continue
        hosts.add(host[: -len(suffix)])
    return hosts
