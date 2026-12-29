"""Tests for the Address rule and Overrides (ADR-0047).

Run: python -m pytest stacks/technitium/modules/technitium/files/internal-view
"""

import pytest
from octodns.record import Record
from octodns.zone import Zone

from internal_view import Rules, ViewError, derive_internal_view

CLUSTER_TUNNEL = "75182cd7-bb91-4310-b961-5d8967da8b41.cfargotunnel.com."
OTHER_TUNNEL = "3547028d-a927-4f1f-af33-e37e31be0147.cfargotunnel.com."
WAN4 = "176.12.22.76"
WAN6 = "2001:470:6e:43d::2"
TRAEFIK = "10.0.20.203"
CF_ANYCAST = ["104.21.1.1", "172.67.1.1"]

RULES = Rules(
    traefik_ip=TRAEFIK,
    wan_ipv4=WAN4,
    wan_ipv6=WAN6,
    overrides={"git": "10.0.20.200", "vpn": "public"},
)


def proxied(zone, name, _type, value):
    data = {"type": _type, "ttl": 300, "value": value}
    data["octodns"] = {"cloudflare": {"proxied": True, "auto-ttl": True}}
    zone.add_record(Record.new(zone, name, data), replace=True)


def plain(zone, name, _type, values, ttl=3600):
    zone.add_record(
        Record.new(zone, name, {"type": _type, "ttl": ttl, "values": values}),
        replace=True,
    )


def public_zone():
    zone = Zone("viktorbarzin.me.", [])
    proxied(zone, "", "ALIAS", CLUSTER_TUNNEL)
    proxied(zone, "*", "CNAME", CLUSTER_TUNNEL)
    return zone


def no_resolver(fqdn):
    raise AssertionError(f"unexpected public lookup of {fqdn}")


def answers(zone):
    """{(name, type): (ttl, sorted values)} for comparing whole zones."""
    out = {}
    for r in zone.records:
        values = getattr(r, "values", None) or [r.value]
        out[(r.name, r._type)] = (r.ttl, sorted(v.to_rdata_text() if hasattr(v, "to_rdata_text") else str(v) for v in values))
    return out


def derive(zone, worker_hosts=(), resolve=no_resolver, rules=RULES):
    return answers(derive_internal_view(zone, rules, set(worker_hosts), resolve))


def test_apex_and_wildcard_to_cluster_tunnel_become_traefik():
    got = derive(public_zone(), rules=Rules(TRAEFIK, WAN4, WAN6, {}))
    assert got == {
        ("", "A"): (300, [TRAEFIK]),
        ("*", "A"): (300, [TRAEFIK]),
    }


def test_wan_a_becomes_traefik_and_wan_aaaa_is_dropped():
    zone = public_zone()
    plain(zone, "immich", "A", [WAN4], ttl=120)
    plain(zone, "immich", "AAAA", [WAN6], ttl=120)
    got = derive(zone)
    assert got[("immich", "A")] == (120, [TRAEFIK])
    assert ("immich", "AAAA") not in got


def test_non_address_and_other_addresses_are_copied():
    zone = public_zone()
    plain(zone, "", "MX", [
        {"preference": 10, "exchange": "mail.viktorbarzin.me."},
        {"preference": 20, "exchange": "mx2.viktorbarzin.me."},
    ])
    plain(zone, "", "TXT", ["v=spf1 include:spf.brevo.com ~all"])
    plain(zone, "_dmarc", "TXT", ["v=DMARC1\\; p=quarantine"])
    plain(zone, "mx2", "A", ["92.5.132.215"])
    plain(zone, "wifi", "A", ["10.0.20.215"])
    plain(zone, "t", "NS", ["mx2.viktorbarzin.me."])
    zone.add_record(Record.new(zone, "brevo1._domainkey", {
        "type": "CNAME", "ttl": 3600, "value": "b1.viktorbarzin-me.dkim.brevo.com.",
    }))
    got = derive(zone)
    assert got[("", "MX")][1] == ["10 mail.viktorbarzin.me.", "20 mx2.viktorbarzin.me."]
    assert got[("_dmarc", "TXT")] == (3600, ['"v=DMARC1; p=quarantine"'])
    assert got[("mx2", "A")] == (3600, ["92.5.132.215"])
    assert got[("wifi", "A")] == (3600, ["10.0.20.215"])
    assert got[("t", "NS")] == (3600, ["mx2.viktorbarzin.me."])
    assert got[("brevo1._domainkey", "CNAME")] == (3600, ["b1.viktorbarzin-me.dkim.brevo.com."])


def test_proxied_cname_to_pages_is_copied_without_proxy():
    zone = public_zone()
    proxied(zone, "bridge", "CNAME", "bridge-cv2.pages.dev.")
    result = derive_internal_view(zone, RULES, set(), no_resolver)
    rec = next(r for r in result.records if r.name == "bridge")
    assert (rec._type, rec.value) == ("CNAME", "bridge-cv2.pages.dev.")
    assert "cloudflare" not in rec.octodns


def test_other_tunnel_gets_public_answer():
    zone = public_zone()
    proxied(zone, "fleet-ha1", "CNAME", OTHER_TUNNEL)
    got = derive(zone, resolve=lambda fqdn: CF_ANYCAST)
    assert got[("fleet-ha1", "A")] == (300, CF_ANYCAST)
    assert ("fleet-ha1", "CNAME") not in got


def test_worker_only_host_gets_public_answer():
    looked_up = []

    def resolve(fqdn):
        looked_up.append(fqdn)
        return CF_ANYCAST

    got = derive(public_zone(), worker_hosts={"mta-sts"}, resolve=resolve)
    assert got[("mta-sts", "A")] == (300, CF_ANYCAST)
    assert looked_up == ["mta-sts.viktorbarzin.me."]


def test_empty_public_answer_fails_the_run():
    with pytest.raises(ViewError, match="mta-sts"):
        derive(public_zone(), worker_hosts={"mta-sts"}, resolve=lambda f: [])


def test_override_ip_replaces_every_address_record():
    zone = public_zone()
    plain(zone, "git", "A", [WAN4])
    plain(zone, "git", "AAAA", [WAN6])
    got = derive(zone)
    assert got[("git", "A")] == (3600, ["10.0.20.200"])
    assert ("git", "AAAA") not in got


def test_override_ip_applies_to_a_name_riding_the_wildcard():
    rules = Rules(TRAEFIK, WAN4, WAN6, {"vlmcs": "10.0.20.202"})
    got = derive(public_zone(), rules=rules)
    assert got[("vlmcs", "A")] == (300, ["10.0.20.202"])


def test_public_override_keeps_the_wan_address():
    zone = public_zone()
    plain(zone, "vpn", "A", [WAN4], ttl=120)
    got = derive(zone)
    assert got[("vpn", "A")] == (120, [WAN4])


def test_apex_must_point_at_a_tunnel():
    zone = Zone("viktorbarzin.me.", [])
    plain(zone, "", "A", [WAN4])
    with pytest.raises(ViewError, match="apex"):
        derive(zone)


def test_worker_hosts_skip_cluster_scripts_and_wildcards():
    from internal_view import worker_hosts_from_routes

    routes = [
        {"pattern": "mta-sts.viktorbarzin.me/*", "script": "mta-sts"},
        {"pattern": "immich.viktorbarzin.me/*", "script": "outage-failover"},
        {"pattern": "viktorbarzin.me/*", "script": "outage-failover"},
        {"pattern": "*.viktorbarzin.me/x", "script": "other"},
    ]
    got = worker_hosts_from_routes(routes, "viktorbarzin.me.", {"outage-failover"})
    assert got == {"mta-sts"}


def test_worker_hosts_skip_routes_without_a_script():
    # A route with no script is a bypass: Cloudflare runs no Worker there and
    # proxies to the cluster tunnel, so the host keeps the Address rule.
    # The API omits "script" on such routes, or returns null.
    from internal_view import worker_hosts_from_routes

    routes = [
        {"pattern": "vault.viktorbarzin.me/v1/*"},
        {"pattern": "nextcloud.viktorbarzin.me/remote.php*", "script": None},
        {"pattern": "t3.viktorbarzin.me/ws*", "script": ""},
    ]
    got = worker_hosts_from_routes(routes, "viktorbarzin.me.", {"outage-failover"})
    assert got == set()
