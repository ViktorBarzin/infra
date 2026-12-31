# Forgejo crawl

Two alerts cover crawls of Forgejo that get past the Turnstile gate and Anubis
(`stacks/turnstile-gate`):

| Alert | Source | Measures | Fires above | Normal |
|---|---|---|---|---|
| `ForgejoFilterCrawlReachingBackend` | Loki ruler, group "Forgejo crawl" in `stacks/monitoring/modules/monitoring/loki.tf` | 200s on `/<owner>/<repo>/(issues\|pulls)?...` to outside clients over 6h | 50 | 0, at most 8 |
| `ForgejoCpuHigh` | Prometheus, `alert_rules/scrape-and-traffic-anomalies.yaml` | Forgejo CPU, 1h average, for 15m | 1 core | under 0.3 since 2026-10-16 |

Private, CGNAT (tailnet) and ULA sources are excluded from the Loki rule.
Requests refused at the gate or by CrowdSec do not count towards it.

A crawl that gets past the gate but costs little fires neither alert, by design.
A JS crawler on a residential proxy pool, one IP per page, passes Turnstile or
the Anubis fallback, and per-IP bans have nothing to act on (section 4). The
crawls of 2026-10, 2026-11 and 2026-12 each cost Forgejo under 0.3 cores. An
alert on the count of outside addresses (`ForgejoExternalClientSurge`, removed
2026-12-30) fired for days on such crawls with no action to take.

For `ForgejoCpuHigh`, first check whether outside clients cause the load.
Compare the CPU curve with the outside request rate in section 1. Internal
load such as CI image pushes and registry pulls comes from private addresses,
and section 1 excludes it. If section 1 shows no outside surge, the load is
ours.

## 1. Who is it?

Group the backend's outside traffic by user agent and path. Query a 2h window
at a time: metric queries over more than 12h of the traefik stream time out.

```sh
homelab logs query '{namespace="traefik",container="traefik"} |= "forgejo-forgejo-80@kubernetes" !~ `"ClientHost":"(10\.|192\.168\.|172\.|100\.|f[cd])`' --since 2h --limit 5000 > /tmp/fj.jsonl
python3 -c '
import json,collections,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.startswith("{")]
ua=collections.defaultdict(set)
for r in rows: ua[r.get("request_User-Agent","")[:80]].add(r["ClientHost"])
for k,v in sorted(ua.items(),key=lambda x:-len(x[1]))[:5]: print(len(v),"IPs",k)
print(collections.Counter(r["RequestPath"].split("?")[0][:50] for r in rows).most_common(8))
' /tmp/fj.jsonl
```

Many IPs sharing one user agent, each making about ten requests, is the
distributed-crawler shape. Our own tooling arrives from internal addresses and
is already excluded.

## 2. How is it getting past the gate?

The gate logs one JSON event per decision (`{namespace="turnstile-gate",container="gate"}`),
and Anubis logs its challenges in the same namespace (`container="anubis"`).
For one crawler address:

```sh
homelab logs query '{namespace="turnstile-gate"} |= "<ip>"' --since 6h --limit 50
```

| Gate event | Meaning |
|---|---|
| `decision` reason `challenge` | served the Turnstile page (403) |
| `verify_ok` | solved Turnstile; the `tsgate` pass cookie skips Anubis |
| `verify_fail` | Turnstile token rejected; the visitor stays on the page with no way in |
| `verify_unavailable_fallback` | siteverify was down, so the gate set the fallback cookie, which routes the visitor to Anubis |
| `decision` reason `turnstile-down` | the gate cannot fetch the Turnstile script, so browsers go to Anubis (`turnstile_probe` logs each change) |
| Anubis `challenge accepted` | solved the Anubis proof of work |

Pass and fallback cookies are bound to the client's /16 (IPv4) or /48 (IPv6),
so a crawler that uses a fresh IP for every page has to solve again each time.
The 2026-11 crawler did exactly that and still got through: on 2026-11-08 it
solved Turnstile 727 times and took the Anubis fallback about 1,690 times.
Since 2026-12-31 the page can no longer claim that fallback (`docs/agents/ingress.md`,
Turnstile gate), so a crawler that keeps coming has to solve Turnstile for each page.

## 3. Is it costing anything?

```sh
homelab metrics query 'sum(rate(container_cpu_usage_seconds_total{namespace="forgejo",container="forgejo"}[1h]))' --since 6h --step 15m
```

This is the `ForgejoCpuHigh` expression. Daily maxima of the 1h average: the
crawl before the gate (2026-09-02 to 09-10) 1.8 to 3.1 cores, the 2026-10
commit crawl 0.21, the 2026-11 filter crawl 0.10, the 2026-12 commit crawl
0.29. Short 5m peaks run higher, up to about 0.8, on CI pushes.

## 4. Options

- **Banning addresses has nothing to act on** when each IP is used once. On
  2026-11-08 the median crawler IP lived 16s and made 11 requests, and 1 of
  1,113 fetched a second filter page. See `docs/architecture/security.md` on
  per-IP detection.
- **Refuse the request shape.** The filter-list crawl is already refused by
  the Turnstile gate's Forgejo site rule (ADR-0040): count refusals with
  `homelab logs query '{namespace="turnstile-gate",container="gate"} |= "\"event\": \"refused\""' --since 6h`.
  If `ForgejoFilterCrawlReachingBackend` fires again, check whether the crawler
  now sends one of our hostnames as its Referer. A new crawled route with an
  equally unambiguous signature can get its own rule in `forgejo_rules.py`.
- **CrowdSec manual ban** for a crawler that does reuse addresses or prefixes:
  `docs/runbooks/crowdsec-manual-bans.md`.

`ForgejoFilterCrawlReachingBackend` resolves about 6h after the crawl stops,
because it counts over a 6h window. `ForgejoCpuHigh` resolves within about an
hour.
