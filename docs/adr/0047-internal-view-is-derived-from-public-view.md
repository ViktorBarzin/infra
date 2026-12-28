# ADR-0047: The internal view is derived from the public view

- Status: accepted
- Date: 2026-12-11
- Related: ADR-0021 (wildcard DNS), ADR-0033 (external-dns for `.lan`), `docs/architecture/dns.md`, `GLOSSARY.md` (Public view, Internal view, Address rule, Override, View drift)

## Context

`viktorbarzin.me` has two views. Cloudflare holds the **Public view**, which Terraform writes. Technitium holds the **Internal view**, which the Home LAN, the VLANs, pods, the devvm and the tailnet use. On 2026-12-11, seven separate writers fed the Internal view: three CronJobs, external-dns and hand edits. The hourly ingress sync created records but never deleted them. A live comparison found 62 names in both views, 8 names only in the Public view (NXDOMAIN on the LAN), and 64 internal names with no live service. `_dmarc` and the MX set also differed.

## Decision

- **One direction.** The Public view is the source. One reconciler writes the whole Internal view from it. No other writer touches the `viktorbarzin.me` zone in Technitium, and the reconciler reverts hand edits.
- **Same names.** The Internal view holds the Public view's names, including the `*` wildcard. Content is identical except for addresses.
- **Address rule.** A WAN A record, and a proxied CNAME to the cluster tunnel, become the internal Traefik address. AAAA records to Traefik's public IPv6 address are dropped. A name that Cloudflare serves off the cluster (another tunnel or a Worker route) gets its public answer. Every other record is copied with its TTL.
- **Overrides.** Terraform declares the names whose internal address differs from the Address rule: `git`, `mail`, `turn`, `rustdesk` and `vlmcs` get their own LAN address. `vpn` and `xray-reality` keep the WAN address, because Traefik does not carry their ports.
- **Tool.** octoDNS reads Cloudflare and writes Technitium over RFC 2136 and AXFR. A small octoDNS processor applies the Address rule and Overrides. It runs every hour, and `scripts/tg` starts a run after an apply that changed a Cloudflare record (since 2026-12-28; before, after every apply of a stack that could). octoDNS refuses a plan that changes more than 30% of the zone.
- **Private names** go on `viktorbarzin.lan`, as ADR-0021 says.

## Considered options

- **Per-host sync from Ingresses (the design before this ADR).** We dropped it. It missed names without an Ingress, never deleted, and gave seven writers.
- **One Terraform registry that writes both views.** We rejected it. Every stack that writes a Cloudflare record would have to move to it, and the Internal view would change only when that stack is applied.
- **No split horizon.** We rejected it. LAN traffic to proxied apps would go out through Cloudflare, and LAN-only allowlists would see the WAN address.
- **A custom reconciler script.** We rejected it in favour of maintained OSS that already computes and applies the diff.

## Consequences

- A name that exists publicly resolves on the LAN within one run, and a name deleted publicly disappears from the LAN within one run.
- Every unknown name resolves to Traefik on both views and gets Traefik's 404.
- London resolves `.me` publicly and is not affected.
