"""Unit tests for gate.py. Run: python3 -m unittest discover -s stacks/turnstile-gate/files"""

import ipaddress
import json
import socket
import threading
import unittest
import urllib.error
import urllib.request

import gate

DOMAIN = "viktorbarzin.me"
SITE = "blog.viktorbarzin.me"
NOW = 1_800_000_000.0
HTML = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
CHROME = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/155.0.0.0 Safari/537.36"
GOOGLEBOT = "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
UNTRUSTED = "203.0.113.7"


def make_config(**over: object) -> gate.Config:
    base = dict(
        sitekey="0x4AAAAsitekey",
        secret="widget-secret",
        cookie_key=b"k" * 32,
        domain=DOMAIN,
        challenge_origin="https://challenge.viktorbarzin.me",
        action="site-gate",
        mode=gate.MODE_ON,
        trusted=[ipaddress.ip_network(c) for c in gate.DEFAULT_TRUSTED_CIDRS],
    )
    base.update(over)
    return gate.Config(**base)  # type: ignore[arg-type]


CFG = make_config()


def req(**over: object) -> gate.Request:
    base: dict = dict(method="GET", real_ip=UNTRUSTED, accept=HTML, ua=CHROME, cookie="",
                      uri="/posts/hello", host=SITE, strict=False)
    base.update(over)
    return gate.Request(**base)


def signed(kind: str = gate.KIND_PASS, name: str = gate.PASS_COOKIE, cfg: gate.Config = CFG, now: float = NOW,
           ip: str = UNTRUSTED) -> str:
    value = gate.sign(cfg, {"id": "abc123", "k": kind, "exp": int(now) + 3600, "net": gate.net_of(ip)})
    return f"other=1; {name}={value}"


PASS = signed()
FALLBACK = signed(kind=gate.KIND_FALLBACK, name=gate.FALLBACK_COOKIE)


class DecideCase(unittest.TestCase):
    def assertSkip(self, d: gate.Decision, reason: str) -> None:
        """200 with the header: no Anubis, straight to the site."""
        self.assertEqual((d.status, d.reason, d.headers.get(gate.PASS_HEADER)), (200, reason, "1"))

    def assertAnubis(self, d: gate.Decision, reason: str) -> None:
        """200 without the header: the visitor gets Anubis."""
        self.assertEqual(d.status, 200)
        self.assertEqual(d.reason, reason)
        self.assertNotIn(gate.PASS_HEADER, d.headers)

    def assertChallenge(self, d: gate.Decision) -> None:
        self.assertEqual((d.status, d.reason), (403, "challenge"))
        self.assertNotIn(gate.PASS_HEADER, d.headers)


class StandardVariantTest(DecideCase):
    """Sites with no Anubis of their own: only HTML pages for browsers are checked."""

    def test_untrusted_browser_html_gets_the_challenge(self) -> None:
        self.assertChallenge(gate.decide(CFG, req(), NOW))

    def test_head_is_treated_like_get(self) -> None:
        self.assertChallenge(gate.decide(CFG, req(method="HEAD"), NOW))

    def test_pass_cookie_skips_anubis_on_every_request(self) -> None:
        for accept in (HTML, "text/css,*/*;q=0.1", "*/*"):
            d = gate.decide(CFG, req(accept=accept, cookie=PASS), NOW)
            self.assertSkip(d, "pass")
            self.assertEqual(d.cookie_id, "abc123")

    def test_writes_trusted_and_missing_ip_skip(self) -> None:
        for m in ("POST", "PUT", "PATCH", "DELETE", "OPTIONS"):
            self.assertSkip(gate.decide(CFG, req(method=m), NOW), "method")
        for ip in ("10.0.10.10", "192.168.1.5", "172.16.0.9", "100.64.1.2", "fd00::1", "fe80::1"):
            self.assertSkip(gate.decide(CFG, req(real_ip=ip), NOW), "trusted")
        for ip in ("", "not-an-ip"):
            self.assertSkip(gate.decide(CFG, req(real_ip=ip), NOW), "no-ip")

    def test_public_ipv6_is_not_trusted(self) -> None:
        self.assertChallenge(gate.decide(CFG, req(real_ip="2a00:23c6::1"), NOW))

    def test_non_browser_clients_skip(self) -> None:
        # Phone apps, git, curl, feed readers: these sites have no check today.
        for ua in ("git/2.43.0", "curl/8.5.0", "okhttp/4.12.0", "Immich_Android_1.120", ""):
            self.assertSkip(gate.decide(CFG, req(ua=ua), NOW), "not-browser")

    def test_non_html_requests_from_browsers_skip(self) -> None:
        for accept in ("text/css,*/*;q=0.1", "image/avif,image/webp,*/*", "*/*", "application/json", ""):
            self.assertSkip(gate.decide(CFG, req(accept=accept), NOW), "not-html")

    def test_browser_ua_declaring_a_bot_goes_to_anubis(self) -> None:
        # Anubis lets IP-verified search engines through and challenges the rest.
        for ua in (GOOGLEBOT, "Mozilla/5.0 (compatible; bingbot/2.0)", "Mozilla/5.0 (compatible; Discordbot/2.0)"):
            self.assertAnubis(gate.decide(CFG, req(ua=ua), NOW), "declared-bot")

    def test_fallback_cookie_goes_to_anubis_and_never_passes(self) -> None:
        self.assertAnubis(gate.decide(CFG, req(cookie=FALLBACK), NOW), "fallback")

    def test_bad_pass_cookies_do_not_pass(self) -> None:
        good = PASS.split(gate.PASS_COOKIE + "=", 1)[1]
        body, mac = good.rsplit(".", 1)
        for c in (f"{gate.PASS_COOKIE}={body}.{'0' * len(mac)}", f"{gate.PASS_COOKIE}={body[:-2]}xx.{mac}",
                  f"{gate.PASS_COOKIE}=garbage", signed(now=NOW - 7200),
                  signed(cfg=make_config(cookie_key=b"x" * 32)),
                  signed(kind=gate.KIND_FALLBACK, name=gate.PASS_COOKIE)):
            self.assertChallenge(gate.decide(CFG, req(cookie=c), NOW))


class NetworkBindingTest(DecideCase):
    """A pass or fallback works only from the network that earned it, so one
    solve cannot be shared across a crawler's pool of residential IPs."""

    def test_net_of(self) -> None:
        self.assertEqual(gate.net_of("203.0.113.7"), "203.0.0.0/16")
        self.assertEqual(gate.net_of("2a00:23c6:1234:5678::1"), "2a00:23c6:1234::/48")
        self.assertEqual(gate.net_of("::ffff:203.0.113.7"), "203.0.0.0/16")
        self.assertEqual(gate.net_of("garbage"), "")

    def test_pass_from_the_same_network_works(self) -> None:
        self.assertSkip(gate.decide(CFG, req(real_ip="203.0.200.1", cookie=PASS), NOW), "pass")

    def test_pass_from_another_network_is_challenged(self) -> None:
        self.assertChallenge(gate.decide(CFG, req(real_ip="198.51.100.9", cookie=PASS), NOW))

    def test_fallback_from_another_network_is_challenged(self) -> None:
        self.assertChallenge(gate.decide(CFG, req(real_ip="198.51.100.9", cookie=FALLBACK), NOW))

    def test_other_address_family_is_accepted(self) -> None:
        # Dual-stack browsers reach DNS-only and proxied hosts over different
        # families; the binding only applies within one family.
        v6_pass = signed(ip="2a00:23c6:1234:5678::1")
        self.assertSkip(gate.decide(CFG, req(real_ip=UNTRUSTED, cookie=v6_pass), NOW), "pass")
        self.assertChallenge(gate.decide(CFG, req(real_ip="2001:db8::1", cookie=v6_pass), NOW))

    def test_cookie_without_a_network_is_rejected(self) -> None:
        value = gate.sign(CFG, {"id": "x", "k": gate.KIND_PASS, "exp": int(NOW) + 60})
        self.assertChallenge(gate.decide(CFG, req(cookie=f"{gate.PASS_COOKIE}={value}"), NOW))


class NoClientFallbackTest(unittest.TestCase):
    """The browser cannot ask for Anubis: a crawler that let Turnstile time out
    used to claim the fallback cookie this way and then solve Anubis."""

    def serve(self) -> str:
        server = gate.ThreadingHTTPServer(("127.0.0.1", 0), gate.make_handler(CFG, gate.TokenCache(),
                                                                              gate.CloudflareProbe(lambda: None)))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def test_fallback_endpoint_is_gone(self) -> None:
        base = self.serve()
        for path in ("/fallback", "/_gate/fallback"):
            body = json.dumps({"reason": "no-callback-15s", "nonce": "x"}).encode()
            request = urllib.request.Request(base + path, data=body, headers={"X-Real-Ip": UNTRUSTED})
            with self.assertRaises(urllib.error.HTTPError) as caught:
                urllib.request.urlopen(request, timeout=5)
            self.assertEqual(caught.exception.code, 404, path)
            self.assertNotIn(gate.FALLBACK_COOKIE, caught.exception.headers.get("Set-Cookie", ""), path)

    def test_page_never_asks_for_the_fallback(self) -> None:
        body = gate.decide(CFG, req(), NOW).body
        self.assertNotIn("/fallback", body)
        self.assertNotIn("nonce", body.lower())


class CloudflareProbeTest(DecideCase):
    """Anubis replaces the challenge only while the gate itself cannot reach Cloudflare."""

    def probe(self, results: "list[bool]") -> gate.CloudflareProbe:
        outcomes = iter(results)

        def fetch() -> None:
            if not next(outcomes):
                raise urllib.error.URLError("down")

        return gate.CloudflareProbe(fetch, failures=2)

    def test_down_after_two_failures_up_after_one_success(self) -> None:
        p = self.probe([False, False, False, True])
        self.assertEqual([p.check()[0] for _ in range(4)], [False, True, False, True])
        self.assertTrue(p.up)

    def test_one_failure_is_not_an_outage(self) -> None:
        p = self.probe([False, True, False, True])
        for _ in range(4):
            p.check()
            self.assertTrue(p.up)

    def test_browsers_go_to_anubis_while_cloudflare_is_down(self) -> None:
        self.assertAnubis(gate.decide(CFG, req(), NOW, turnstile_up=False), "turnstile-down")
        self.assertAnubis(gate.decide(CFG, req(strict=True), NOW, turnstile_up=False), "turnstile-down")
        # Passes, skips and site rules do not depend on Cloudflare.
        self.assertSkip(gate.decide(CFG, req(cookie=PASS), NOW, turnstile_up=False), "pass")
        self.assertSkip(gate.decide(CFG, req(accept="*/*"), NOW, turnstile_up=False), "not-html")
        refused = gate.decide(CFG, req(host="forgejo.viktorbarzin.me", site="forgejo",
                                       uri="/viktor/infra/issues?labels=1"), NOW, turnstile_up=False)
        self.assertEqual(refused.status, 403)


class StrictVariantTest(DecideCase):
    """The Anubis sites: only a Turnstile pass skips Anubis, as in the canary."""

    def strict(self, **over: object) -> gate.Decision:
        return gate.decide(CFG, req(strict=True, **over), NOW)

    def test_challenge_and_pass(self) -> None:
        self.assertChallenge(self.strict())
        self.assertSkip(self.strict(accept="*/*", cookie=PASS), "pass")

    def test_everything_else_goes_to_anubis(self) -> None:
        cases = {
            "method": dict(method="POST"),
            "trusted": dict(real_ip="10.0.10.10"),
            "no-ip": dict(real_ip=""),
            "not-browser": dict(ua="curl/8.5.0"),
            "declared-bot": dict(ua=GOOGLEBOT),
            "not-html": dict(accept="*/*"),
            "fallback": dict(cookie=FALLBACK),
        }
        for reason, over in cases.items():
            self.assertAnubis(self.strict(**over), reason)


FORGEJO = "forgejo.viktorbarzin.me"
COLD_FILTER = "/viktor/infra/pulls?q=&type=all&sort=latest&state=open&labels=12%2C13%2C14&milestone=0&project=-1"


class SiteRuleTest(DecideCase):
    """Site rules (ADR-0040): run for an ingress that opted in, before any challenge."""

    def forgejo(self, cfg: gate.Config = CFG, **over: object) -> gate.Decision:
        base: dict = dict(strict=True, site="forgejo", host=FORGEJO, uri=COLD_FILTER)
        base.update(over)
        return gate.decide(cfg, req(**base), NOW)

    def assertRefused(self, d: gate.Decision) -> None:
        self.assertEqual((d.status, d.reason), (403, "forgejo-cold-filter"))
        self.assertNotIn(gate.PASS_HEADER, d.headers)
        self.assertIn("Open this view from the list", d.body)
        self.assertEqual(d.headers.get("Content-Type"), "text/html; charset=utf-8")

    def test_cold_filtered_list_is_refused_without_a_challenge(self) -> None:
        for referer in ("", "https://www.google.com/", "https://viktorbarzin.me.example.com/",
                        "https://example.com/viktorbarzin.me", "not a url"):
            self.assertRefused(self.forgejo(referer=referer))

    def test_refused_whatever_the_client_says_it_is(self) -> None:
        for over in (dict(ua="curl/8.5.0"), dict(ua=GOOGLEBOT), dict(accept="*/*"), dict(cookie=FALLBACK)):
            self.assertRefused(self.forgejo(**over))

    def test_a_click_from_our_sites_gets_the_normal_check(self) -> None:
        for referer in ("https://forgejo.viktorbarzin.me/viktor/infra/pulls",
                        "https://anubis.viktorbarzin.me/",  # back from the Anubis fallback
                        "https://challenge.viktorbarzin.me/", "https://viktorbarzin.me/"):
            self.assertChallenge(self.forgejo(referer=referer))

    def test_pass_trusted_writes_and_open_mode_are_never_refused(self) -> None:
        self.assertSkip(self.forgejo(cookie=PASS), "pass")
        self.assertAnubis(self.forgejo(real_ip="192.168.1.5"), "trusted")
        self.assertAnubis(self.forgejo(method="POST"), "method")
        self.assertAnubis(self.forgejo(make_config(mode=gate.MODE_OPEN)), "mode-open")

    def test_still_refused_when_turnstile_is_switched_to_anubis(self) -> None:
        # The rule does not depend on Turnstile, so the anubis switch leaves it on.
        self.assertRefused(self.forgejo(make_config(mode=gate.MODE_ANUBIS)))

    def test_other_pages_and_other_sites_are_untouched(self) -> None:
        self.assertChallenge(self.forgejo(uri="/viktor/infra/pulls"))
        self.assertChallenge(self.forgejo(uri="/viktor/infra/src/branch/master/README.md"))
        self.assertChallenge(self.forgejo(site=""))  # an ingress that did not opt in
        self.assertChallenge(self.forgejo(site="nonexistent"))

    def test_site_rules_are_named_by_the_middleware(self) -> None:
        self.assertEqual(sorted(gate.SITE_RULES), ["forgejo"])


class ModeTest(DecideCase):
    def test_open_mode_never_challenges(self) -> None:
        cfg = make_config(mode=gate.MODE_OPEN)
        self.assertSkip(gate.decide(cfg, req(), NOW), "mode-open")
        # Strict sites keep their own Anubis, exactly as before the canary.
        self.assertAnubis(gate.decide(cfg, req(strict=True), NOW), "mode-open")

    def test_anubis_mode_sends_browsers_to_anubis(self) -> None:
        cfg = make_config(mode=gate.MODE_ANUBIS)
        self.assertAnubis(gate.decide(cfg, req(), NOW), "mode-anubis")
        self.assertAnubis(gate.decide(cfg, req(strict=True), NOW), "mode-anubis")
        # Requests that skip in "on" mode still skip.
        self.assertSkip(gate.decide(cfg, req(accept="*/*"), NOW), "not-html")

    def test_pass_still_honoured_in_every_mode(self) -> None:
        for mode in gate.MODES:
            d = gate.decide(make_config(mode=mode), req(cookie=PASS), NOW)
            self.assertEqual(d.headers.get(gate.PASS_HEADER), "1", mode)

    def test_parse_mode(self) -> None:
        self.assertEqual(gate.parse_mode("anubis"), gate.MODE_ANUBIS)
        self.assertEqual(gate.parse_mode("bogus"), gate.MODE_ON)


class ChallengePageTest(unittest.TestCase):
    def test_page_posts_to_the_challenge_host(self) -> None:
        d = gate.decide(CFG, req(), NOW)
        self.assertIn("0x4AAAAsitekey", d.body)
        self.assertIn('"site-gate"', d.body)
        self.assertIn('"https://challenge.viktorbarzin.me"', d.body)
        self.assertIn('credentials: "include"', d.body)
        # A siteverify outage sets the Anubis cookie, so the page reloads into it.
        self.assertIn("j.ok || j.fallback", d.body)
        self.assertEqual(d.headers.get("Cache-Control"), "no-store")
        self.assertTrue(d.headers.get("Content-Type", "").startswith("text/html"))


class HostTest(unittest.TestCase):
    def test_host_allowed(self) -> None:
        for h in ("viktorbarzin.me", "blog.viktorbarzin.me", "a.b.viktorbarzin.me", "BLOG.viktorbarzin.me"):
            self.assertTrue(gate.host_allowed(CFG, h), h)
        for h in ("evilviktorbarzin.me", "viktorbarzin.me.evil.com", "", "example.com"):
            self.assertFalse(gate.host_allowed(CFG, h), h)

    def test_cors_only_for_https_origins_in_the_domain(self) -> None:
        h = gate.cors_headers(CFG, "https://blog.viktorbarzin.me")
        self.assertEqual(h["Access-Control-Allow-Origin"], "https://blog.viktorbarzin.me")
        self.assertEqual(h["Access-Control-Allow-Credentials"], "true")
        self.assertEqual(h["Vary"], "Origin")
        for origin in ("http://blog.viktorbarzin.me", "https://evil.com", "https://blog.viktorbarzin.me.evil.com",
                       "https://blog.viktorbarzin.me:8443", "null", ""):
            self.assertEqual(gate.cors_headers(CFG, origin), {}, origin)


class CookieTest(unittest.TestCase):
    def test_round_trip_and_expiry(self) -> None:
        v = gate.sign(CFG, {"id": "x", "k": gate.KIND_PASS, "exp": int(NOW) + 10})
        self.assertEqual(gate.unsign(CFG, v, NOW)["id"], "x")  # type: ignore[index]
        self.assertIsNone(gate.unsign(CFG, v, NOW + 11))

    def test_cookie_covers_the_whole_domain(self) -> None:
        h = gate.set_cookie(CFG, gate.PASS_COOKIE, "v", 100)
        for attr in ("Path=/", "Max-Age=100", "Domain=viktorbarzin.me", "Secure", "HttpOnly", "SameSite=Lax"):
            self.assertIn(attr, h)

    def test_fallback_cookie_cannot_act_as_a_pass(self) -> None:
        h = gate.fallback_cookie(CFG, UNTRUSTED, NOW)
        self.assertTrue(h.startswith(gate.FALLBACK_COOKIE + "="))
        self.assertIn("Max-Age=3600", h)
        value = h.split("=", 1)[1].split(";", 1)[0]
        d = gate.decide(CFG, req(cookie=f"{gate.PASS_COOKIE}={value}"), NOW)
        self.assertNotIn(gate.PASS_HEADER, d.headers)


class FakeSiteverify:
    def __init__(self, result: "dict | Exception") -> None:
        self.result = result
        self.calls: "list[dict]" = []

    def __call__(self, fields: dict, timeout: float) -> dict:
        self.calls.append(fields)
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


OK = {"success": True, "hostname": SITE, "action": "site-gate", "error-codes": []}


class VerifyTest(unittest.TestCase):
    def verify(self, token: str, sv: FakeSiteverify, cache: "gate.TokenCache | None" = None) -> gate.VerifyResult:
        return gate.verify(CFG, token, UNTRUSTED, NOW, sv, cache or gate.TokenCache())

    def test_success_sets_a_domain_pass_cookie(self) -> None:
        sv = FakeSiteverify(dict(OK))
        r = self.verify("tok-1", sv)
        self.assertTrue(r.admitted)
        self.assertEqual(r.event, "verify_ok")
        self.assertIn("Domain=viktorbarzin.me", r.set_cookie)
        self.assertEqual((sv.calls[0]["secret"], sv.calls[0]["response"], sv.calls[0]["remoteip"]),
                         ("widget-secret", "tok-1", UNTRUSTED))
        value = r.set_cookie.split("=", 1)[1].split(";", 1)[0]
        payload = gate.unsign(CFG, value, NOW)
        self.assertEqual((payload["k"], payload["net"]), (gate.KIND_PASS, "203.0.0.0/16"))  # type: ignore[index]

    def test_any_site_in_the_domain_is_accepted(self) -> None:
        for host in ("forgejo.viktorbarzin.me", "viktorbarzin.me", "cc.viktorbarzin.me"):
            self.assertTrue(self.verify("tok-" + host, FakeSiteverify(dict(OK, hostname=host))).admitted, host)

    def test_rejections(self) -> None:
        cases = {
            "success-false": {"success": False, "error-codes": ["invalid-input-response"]},
            "foreign-hostname": dict(OK, hostname="evil.example"),
            "lookalike-hostname": dict(OK, hostname="evilviktorbarzin.me"),
            "wrong-action": dict(OK, action="other"),
        }
        for name, result in cases.items():
            r = self.verify("tok-" + name, FakeSiteverify(result))
            self.assertEqual((r.admitted, r.set_cookie, r.event), (False, "", "verify_fail"), name)

    def test_empty_or_huge_token_never_calls_siteverify(self) -> None:
        for token in ("", "x" * 5000):
            sv = FakeSiteverify(dict(OK))
            self.assertFalse(self.verify(token, sv).admitted)
            self.assertEqual(sv.calls, [])

    def test_reused_token_is_rejected(self) -> None:
        sv, cache = FakeSiteverify(dict(OK)), gate.TokenCache()
        self.assertTrue(self.verify("tok-reuse", sv, cache).admitted)
        r = self.verify("tok-reuse", sv, cache)
        self.assertEqual((r.admitted, r.event, len(sv.calls)), (False, "verify_reuse", 1))

    def test_token_cache_forgets_after_lifetime(self) -> None:
        c = gate.TokenCache(ttl=300)
        self.assertTrue(c.first_use("a", NOW))
        self.assertFalse(c.first_use("a", NOW + 299))
        self.assertTrue(c.first_use("a", NOW + 301))

    def test_siteverify_unavailable_gives_the_fallback_not_a_pass(self) -> None:
        # Junk tokens during a Cloudflare outage must not mint 30-day passes.
        for exc in (socket.timeout("timed out"), urllib.error.URLError("down"),
                    urllib.error.HTTPError(gate.SITEVERIFY, 503, "unavailable", {}, None)):  # type: ignore[arg-type]
            r = self.verify("tok-x", FakeSiteverify(exc))
            self.assertEqual((r.admitted, r.event), (False, "verify_unavailable_fallback"), repr(exc))
            self.assertTrue(r.set_cookie.startswith(gate.FALLBACK_COOKIE + "="), repr(exc))

    def test_siteverify_4xx_is_a_rejection(self) -> None:
        r = self.verify("tok-y", FakeSiteverify(urllib.error.HTTPError(gate.SITEVERIFY, 400, "bad", {}, None)))  # type: ignore[arg-type]
        self.assertFalse(r.admitted)


class ParseTest(unittest.TestCase):
    def test_cookie_parsing(self) -> None:
        self.assertEqual(gate.parse_cookies("a=1; b=two=2;c"), {"a": "1", "b": "two=2"})

    def test_first_valid_duplicate_cookie_wins(self) -> None:
        # A host-only canary cookie and the new domain cookie can both be sent.
        value = PASS.split(gate.PASS_COOKIE + "=", 1)[1]
        for cookies in (f"{gate.PASS_COOKIE}=garbage; {gate.PASS_COOKIE}={value}",
                        f"{gate.PASS_COOKIE}={value}; {gate.PASS_COOKIE}=garbage"):
            d = gate.decide(CFG, req(cookie=cookies), NOW)
            self.assertEqual(d.headers.get(gate.PASS_HEADER), "1", cookies)

    def test_wants_html(self) -> None:
        self.assertTrue(gate.wants_html(HTML))
        self.assertTrue(gate.wants_html("TEXT/HTML"))
        self.assertFalse(gate.wants_html("text/html;q=0"))
        self.assertFalse(gate.wants_html("*/*"))

    def test_trusted_cidrs_from_env_string(self) -> None:
        self.assertEqual([str(n) for n in gate.parse_cidrs("10.0.0.0/8, fc00::/7")], ["10.0.0.0/8", "fc00::/7"])

    def test_log_line_is_json(self) -> None:
        self.assertEqual(json.loads(gate.format_event({"event": "x"}, NOW))["event"], "x")


if __name__ == "__main__":
    unittest.main()
