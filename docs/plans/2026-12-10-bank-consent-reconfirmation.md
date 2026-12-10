---
status: approved
plan: true
---

# Bank consents that renew themselves for two years

Every 90 days, each bank feed in Actual Budget stops until its owner logs in to the bank again. With this plan, each owner logs in once every 730 days, and a nightly job confirms the consent every 90 days.

<p class="swatches"><span style="--c:#a5d8ff">users</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#d3f9d8">a part inside it</span> <span style="--c:#ffd8a8">outside service</span></p>

<details><summary>Summary</summary>
GoCardless accepts a 730-day consent with "reconfirmation" on for Amex, Monzo and Revolut.
Actual asks for 90 days, so a start-up patch changes two values in its server code.
A nightly job opens the GoCardless confirm page and presses "Reconfirm". No bank login occurs.
The existing alert fires only when the job did not confirm in time.
</details>

## The whole system

The owner logs in to the bank once. After that, only the job touches GoCardless.

```excalidraw
[
  {"type": "rectangle", "id": "owner", "x": 0, "y": 40, "width": 200, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Bank owner", "fontSize": 18}},
  {"type": "rectangle", "id": "zone", "x": 280, "y": -30, "width": 400, "height": 470, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 294, "y": -20, "text": "namespace actualbudget", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "actual", "x": 330, "y": 40, "width": 300, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "actual-server + patch", "fontSize": 18}},
  {"type": "rectangle", "id": "job", "x": 330, "y": 190, "width": 300, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "bank-reconfirm CronJob", "fontSize": 18}},
  {"type": "rectangle", "id": "sync", "x": 330, "y": 330, "width": 300, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "bank-sync CronJob", "fontSize": 18}},
  {"type": "rectangle", "id": "gc", "x": 780, "y": 40, "width": 220, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "GoCardless", "fontSize": 18}},
  {"type": "rectangle", "id": "bank", "x": 780, "y": 330, "width": 220, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Bank", "fontSize": 18}},
  {"type": "rectangle", "id": "prom", "x": 0, "y": 330, "width": 200, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Prometheus", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "owner"}, "end": {"id": "actual"}, "strokeColor": "#1971c2", "label": {"text": "link, every 730 d", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "actual"}, "end": {"id": "gc"}, "strokeColor": "#495057", "label": {"text": "730-day consent", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "job"}, "end": {"id": "gc"}, "strokeColor": "#495057", "label": {"text": "Reconfirm, every 90 d", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "gc"}, "end": {"id": "bank"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "sync"}, "end": {"id": "prom"}, "strokeColor": "#495057", "label": {"text": "next deadline", "fontSize": 16}}
]
```

| Part | Change |
|---|---|
| actual-server | At start, `sed` sets `access_valid_for_days` to the institution's reconfirmation maximum and adds `reconfirmation: true`. Actual already falls back to 90 days when GoCardless refuses. |
| bank-reconfirm CronJob | New. Nightly, Playwright image. For each consent within 14 days of its 90-day deadline, it calls `POST /agreements/enduser/{id}/reconfirm/` and presses "Reconfirm" on the returned page. |
| bank-sync consent check | Exports the next unconfirmed 90-day deadline, not `accepted + access_valid_for_days`. Adds `bank_sync_consent_reconfirmable`. |
| Alerts | `BankSyncConsentExpiring` fires at 10 days, not 14. New info alert when a linked consent is not reconfirmable, which means the patch stopped matching. |

## One consent over two years

The job has 28 days around each deadline. The owner acts only at day 730.

```excalidraw
[
  {"type": "rectangle", "id": "d0", "x": 0, "y": 0, "width": 220, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "Day 0: owner links,\nbank login + MFA", "fontSize": 16}},
  {"type": "rectangle", "id": "d76", "x": 260, "y": 0, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "Day 76-104: job\npresses Reconfirm", "fontSize": 16}},
  {"type": "rectangle", "id": "dn", "x": 520, "y": 0, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "Same every 90 days,\n8 times", "fontSize": 16}},
  {"type": "rectangle", "id": "d730", "x": 780, "y": 0, "width": 220, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "Day 730: alert,\nowner links again", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "d0"}, "end": {"id": "d76"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "d76"}, "end": {"id": "dn"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "dn"}, "end": {"id": "d730"}, "strokeColor": "#495057"}
]
```

## Rollout

| When | Who | Step |
|---|---|---|
| 2026-12-11 | agent | Apply patch, consent check and alerts. Read one new agreement: `access_valid_for_days` 730, `reconfirmation` true. |
| before 2026-12-22 | Viktor | Re-link Amex in Actual. |
| before 2026-12-23 | Anca | Re-link Amex in Actual. |
| at each expiry, Jan to Feb 2027 | Viktor, Anca | Re-link Monzo and Revolut. |
| about 2027-03-01 | job | First live reconfirmation. The agent watches it and fixes the page selector if needed. |

The reconfirmation page cannot be tested before the first 14-day window opens. Until the job proves itself, the 10-day alert is the fallback.
