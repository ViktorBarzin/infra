# ADR-0034: Net worth reaches the Apple Watch through a ha-sofia sensor

- Status: accepted
- Date: 2026-10-15
- Amended: 2026-10-28, intraday updates (decision 4); 2026-12-28, one chain in the pg-sync sidecar replaces two CronJobs (decisions 1, 4, 7, 8)
- Related: `stacks/wealthfolio/chain.tf`, `stacks/wealthfolio/files/chain.sh`, `stacks/wealthfolio/files/refresh_prices.py` and `net_worth_to_ha.py` (with tests), the pg-sync sidecar in `stacks/wealthfolio/main.tf`, `images/job-runtime/Dockerfile`, alert `WealthfolioChainStale`, Grafana dashboard `wealth` ("Net worth (current)" tile)

## Context

Viktor wants a daily look at his net worth on his Apple Watch (Series 12, paired
with an iPhone): the total and the day's change, glanceable on the watch face.

What exists today:

- Wealthfolio holds the accounts. A pg-sync sidecar mirrors its SQLite into the
  `wealthfolio_sync` Postgres database every hour at :07, and the
  `dav_corrected` view publishes one row per account per day in GBP.
- The `wealthfolio-daily-sync` CronJob (16:00 UTC) is what creates each day's
  valuation rows. It runs after the UK close and in the middle of the US
  session, so US holdings carry an intraday price that the next day's run
  revises. Its schedule serves a "Grafana fresh by 6pm BST" target.
  (Superseded by decision 4's amendment.)
- Weekend rows exist and carry Friday forward, moving by a few pounds of FX.
- The Grafana `wealth` dashboard is admin-only.
- Viktor's iPhone runs the Home Assistant Companion app, registered with both
  ha-sofia and ha-london. The Companion app renders watch complications from
  Jinja templates over HA entities and refreshes them roughly every 15 minutes
  while the face is showing.
- The cluster already pushes sensors into ha-sofia through `POST /api/states`
  (`tuya-bridge/saksii-poller`).

Options considered: an HA Companion complication, a daily ntfy push, and a
native watchOS app. A native app signed with a free Apple ID expires every
7 days, and keeping it running needs a paid developer account, which the
zero-cost rule rules out. A push notification does not stay on the face. The
Companion app is already installed and needs no new account.

## Decision

```mermaid
flowchart TD
  subgraph POD["wealthfolio pod, pg-sync sidecar crond: files/chain.sh"]
    P["1. prices (weekdays 07:00-21:45 UTC, every 15 min)<br/>POST market-data/sync, wait for portfolio:update-complete"]
    C["2. copy SQLite to wealthfolio_sync<br/>(hourly at :07 outside those hours)"]
    N["3. net_worth_to_ha.py<br/>GET the sensor, POST only when it differs"]
    P --> C --> N
  end
  N -->|"POST /api/states/sensor.net_worth"| HA["ha-sofia"]
  HA --> APP["HA Companion app on iPhone"]
  APP --> W["Apple Watch circular complication<br/>total + daily change"]
```

1. **Path.** Amended 2026-12-28. The last step of the wealthfolio chain
   (decision 4), `net_worth_to_ha.py`, reads `dav_corrected` straight after
   each copy to Postgres and POSTs `sensor.net_worth` to ha-sofia. It first
   reads HA's copy of the sensor with one GET and POSTs only when the state or
   an attribute differs, so an unchanged value writes nothing to HA's
   recorder. ha-sofia was chosen for the existing push pattern and its 30-day
   recorder. Until 2026-12-28 this was the CronJob `net-worth-to-ha`, which
   POSTed every 15 min whether or not the value had moved.
2. **Total.** The sum, over every account in `accounts`, of its last-known
   value on the latest valuation date. This is the Grafana "Net worth
   (current)" figure. Using each account's last-known value means an account
   whose row lands late stays in the sum.
3. **Daily change.** The total on the last weekday minus the total on the
   weekday before it, both from the data. Saturday, Sunday and Monday before
   the recalc show Friday's move. A market-holiday weekday shows roughly £0
   (FX only).
4. **Snapshot timing.** Amended 2026-10-28 and 2026-12-28. The original
   decision kept the 16:00 UTC recalc, so on a weekday morning the watch
   showed only the FX move on the US holding (£112 on 2026-10-28, when the
   market move was larger). One chain now runs in the wealthfolio pod's
   pg-sync sidecar, from its busybox crond (`files/chain.sh`):
   - Weekdays, every 15 min from 07:00 to 21:45 UTC (LSE open to US close):
     `refresh_prices.py` logs in, opens Wealthfolio's event stream, POSTs
     `/api/v1/market-data/sync` and waits for the `portfolio:update-complete`
     that follows its `market:sync-start` (about a second). Then the copy to
     Postgres, then the HA step.
   - Other hours, hourly at :07: the copy, then the HA step. Nights and
     weekends rely on Wealthfolio's internal 6-hourly recalc.

   The watch is at most about 15 min behind Yahoo's price, plus the
   Companion app's own ~15 min complication refresh. Until 2026-12-28 the
   three steps were three schedules 2 min apart (the CronJob
   `wealthfolio-daily-sync` at :00, the sidecar copy at :02, the CronJob
   `net-worth-to-ha` at :04), each CronJob run a new pod: about 140 pods a
   day. A failed price refresh still copies and posts what Wealthfolio has; a
   failed copy stops the chain.
5. **Watch face.** A circular complication built in the Companion app's
   complication builder (Settings → Companion app → Complications, app
   2026.9.3), source Template, server ha-sofia. Two lines, no gauge and no
   icon: the total in the Value slot, rounded to the nearest £1k (`£1.482M`), and the change in
   the Title slot under it (`▼£4.2k`, `▲£640` under £1k, `±£0` when flat).
   The text colour comes from
   `change_color` through the builder's Text color template, and it applies
   to both lines. The sensor carries both strings preformatted as
   `total_short` and `change_short`, so the templates only read attributes.
   A corner slot was tried first, but its curved text renders smaller than
   the circular slot's flat text.
6. **Staleness.** When the latest valuation is more than 3 days old the change
   reads `—` and `change_color` turns grey, so an old number is not mistaken
   for today's. No separate alert.
7. **Runtime.** The pg-sync sidecar runs on `ghcr.io/viktorbarzin/job-runtime`
   (python3, psql, sqlite3, curl, busybox crond), so it installs nothing on
   start. The scripts come from the `wealthfolio-chain` ConfigMap, mounted at
   `/chain`. The ha-sofia token comes from its canonical Vault entry
   (`secret/openclaw`, `skill_secrets.home_assistant_sofia_token`) through an
   ExternalSecret, and the Wealthfolio password from `secret/wealthfolio`
   `web_password` through `wealthfolio-secrets`.
8. **Failure signal.** Added 2026-12-28. A run in which every step succeeded
   pushes `wealthfolio_chain_last_success_timestamp_seconds` to the
   Pushgateway, and `WealthfolioChainStale` fires when it is over 3 hours old.
   This replaces `CronJobFailingRepeatedly`, which covered the two CronJobs
   but cannot see crond inside a pod.

### Sensor contract

The example values are illustrative.

`sensor.net_worth`, state = total in whole GBP, attributes:

| Attribute | Example | Meaning |
|---|---|---|
| `total_short` | `£1.482M` | Top line of the complication |
| `change` | `-4210.55` | Daily change in GBP, `null` with fewer than two weekdays of data |
| `change_short` | `▼£4.2k` | Bottom line of the complication, shown without `£` |
| `change_color` | `#FF3B30` | Green up, red down, grey flat or stale |
| `as_of` / `compared_to` | `2026-10-15` / `2026-10-14` | The two weekdays compared |
| `latest_valuation` | `2026-10-15` | Newest row in `dav_corrected` |
| `stale` | `false` | Latest valuation older than 3 days |

## Consequences

- The total is visible on the watch face to anyone nearby, at the rounded
  precision chosen for that reason.
- Net worth history now also lives in ha-sofia's recorder (30 days).
- A state set through `/api/states` does not survive an HA restart. The next
  chain run finds no sensor with its GET and POSTs it: within 15 minutes on
  weekdays 07:00-22:00 UTC, within an hour otherwise (before 2026-12-28,
  within 15 minutes at all hours).
- On weekdays the watch and the Grafana tiles carry intraday prices, and
  today's change is measured against yesterday's close.

## Setup notes

Answers to the open questions this ADR started with, found while setting it
up on the watch:

- Server. A template complication has its own Server picker, which
  pre-selects the first server. With the other server selected, the templates
  rendered `None None`. Choosing ha-sofia fixed it, so the job does not need
  to push to ha-london.
- Colour. Each colour in the builder (gauge, icon, text) has its own template
  row. `change_color` belongs in the Text color row.
- The Title slot holds its own template, separate from the Display name
  template. The phone's preview leaves such a slot blank, but the watch
  renders it
  ([home-assistant/iOS#5844](https://github.com/home-assistant/iOS/issues/5844)).
- The watch keeps its own copy of each complication. After an edit, the
  Reload Complications button in the Complications list sends the new
  version to the watch. Until then the watch renders the old one.
- The CrowdSec AppSec rules in front of ha-sofia return 403 for a template
  containing `replace('£', '')`, so the templates avoid `replace`. The other
  templates here pass.
- Faces that tint their complications show `change_color` as the face's own
  tint. The colour shows on full-colour faces.
- The legacy complications screen does not refresh its complications
  ([home-assistant/iOS#5830](https://github.com/home-assistant/iOS/issues/5830)),
  so this uses the builder.
