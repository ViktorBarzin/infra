# Data model: Error pages

## Site entry (built by `stacks/cloudflared/modules/cloudflared/host_classes.tf` from the live routers)

| Field | Source | Notes |
|---|---|---|
| host | Ingress or IngressRoute host | Key |
| name | `gethomepage.dev/name` | Empty: the page shows `viktorbarzin.me` (site.fallback) |
| description | `gethomepage.dev/description` | Empty: no description line |
| class | as spec 004 | anonymous, forward-auth, never |
| waiting_page | as spec 004 | Sablier dynamic mode |
| network_only | a router uses `ipAllowList` or `ipWhiteList` | New. Gates the 403 swap (swap.statuses) |

## Cause (`modules/error_page/causes.json`)

| Field | Example |
|---|---|
| key | `outage`, `500`, `502`, `503`, `504`, `403`, `404` |
| status | 503 for `outage`; the key's code otherwise |
| headline | `{{site}} hit an error` |
| body | `Something went wrong inside {{site}} while loading this page. Try again in a minute.` |
| dot | `red`, `amber`, `grey` |
| status_list | true for `outage` and 500-504 (status.list-on-5xx) |

## Error page render input

site name, site description, cause, the request host (unknown-host only), the time it was made (UTC; the page shows it in the visitor's time zone).

## Saved copy (spec 004) gains

`x-saved-at`: ISO 8601 UTC time the copy was stored. Missing on copies stored before this change.
