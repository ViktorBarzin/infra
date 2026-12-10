"""Reconfirm one Actual Budget user's GoCardless bank consents every 90 days.

A UK consent created with "reconfirmation": true lasts up to 730 days, but the
holder must reconfirm it on a GoCardless page every 90 days. The page opens 14
days before each 90-day deadline and stays open 14 days after it. No bank
login is involved. This job presses "Reconfirm" on that page for the holder,
then exports the next deadline for BankSyncConsentExpiring.

Rules: https://bankaccountdata.zendesk.com/hc/en-gb/articles/20808205335452
Runbook: docs/runbooks/actualbudget-bank-sync.md, "Consent reconfirmation".

Consents without the flag (90 days, the old kind) are left to the consent
check in the bank-sync CronJob, which skips the flagged ones.
"""

from __future__ import annotations

import json
import math
import os
import re
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

GC = "https://bankaccountdata.gocardless.com/api/v2"
PERIOD = timedelta(days=90)
WINDOW = timedelta(days=14)


@dataclass(frozen=True)
class Consent:
    accepted: datetime
    valid_days: int
    reconfirmed: datetime | None


@dataclass(frozen=True)
class Plan:
    deadline: datetime
    act: bool


def plan(c: Consent, now: datetime) -> Plan:
    """The next 90-day deadline that is not yet reconfirmed, and whether to act now.

    Deadlines fall at accepted + 90 days * k. The current one is the first that
    is still reconfirmable, so a deadline stays current through its 14-day grace.
    A reconfirmation made inside its window moves the deadline one period on.
    The last deadline is the access end, which only a new bank link renews.
    """
    end = c.accepted + timedelta(days=c.valid_days)
    k = max(1, math.ceil((now - c.accepted - WINDOW) / PERIOD))
    deadline = c.accepted + k * PERIOD
    if c.reconfirmed is not None and c.reconfirmed >= deadline - WINDOW:
        deadline += PERIOD
    deadline = min(deadline, end)
    act = deadline < end and deadline - WINDOW <= now <= deadline + WINDOW
    return Plan(deadline, act)


def parse_time(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def last_reconfirmed(record: dict | None) -> datetime | None:
    """When the latest reconfirmation covered every account, else None."""
    if not record:
        return None
    accounts = record.get("accounts") or {}
    times = [a.get("reconfirmed") or "" for a in accounts.values()]
    if not times or any(t == "" for t in times):
        return None
    return min(parse_time(t) for t in times)


class GoCardless:
    def __init__(self, secret_id: str, secret_key: str) -> None:
        self.token = ""
        self.token = self.call("POST", "/token/new/", {"secret_id": secret_id, "secret_key": secret_key})["access"]

    def call(self, method: str, path: str, body: dict | None = None) -> dict:
        url = path if path.startswith("http") else GC + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("accept", "application/json")
        if data is not None:
            req.add_header("content-type", "application/json")
        if self.token:
            req.add_header("Authorization", f"Bearer {self.token}")
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)

    def requisitions(self) -> list[dict]:
        out, url = [], "/requisitions/?limit=100"
        while url:
            page = self.call("GET", url)
            out += page.get("results", [])
            url = page.get("next")
        return out

    def reconfirmation(self, agreement_id: str) -> dict | None:
        try:
            return self.call("GET", f"/agreements/enduser/{agreement_id}/reconfirm/")
        except urllib.error.HTTPError as e:
            if e.code in (400, 404):  # none created yet
                return None
            raise


def consents(gc: GoCardless) -> list[tuple[str, str, Consent]]:
    """(institution, agreement id, consent) for each institution's newest linked
    requisition, when its agreement carries the reconfirmation flag."""
    newest: dict[str, dict] = {}
    for r in gc.requisitions():
        if r.get("status") != "LN":
            continue
        inst = r["institution_id"]
        if inst not in newest or r["created"] > newest[inst]["created"]:
            newest[inst] = r
    out = []
    for inst, r in sorted(newest.items()):
        ag = gc.call("GET", f"/agreements/enduser/{r['agreement']}/")
        if not ag.get("reconfirmation") or not ag.get("accepted"):
            continue
        rec = gc.reconfirmation(ag["id"])
        out.append((inst, ag["id"], Consent(parse_time(ag["accepted"]), int(ag["access_valid_for_days"]), last_reconfirmed(rec))))
    return out


BUTTONS = [re.compile(p, re.I) for p in (r"reconfirm all", r"^\s*reconfirm\s*$", r"reconfirm", r"^\s*confirm\s*$")]


def press_reconfirm(url: str, confirmed) -> str:
    """Open the reconfirmation page and press its button until the API reports
    every account reconfirmed. Returns the page text for the log."""
    from playwright.sync_api import sync_playwright

    with sync_playwright() as p:
        browser = p.chromium.launch()
        page = browser.new_page()
        page.goto(url, wait_until="networkidle", timeout=60_000)
        for _ in range(3):
            for box in page.get_by_role("checkbox").all():
                if box.is_visible() and not box.is_checked():
                    box.check()
            button = next((b for name in BUTTONS for b in page.get_by_role("button", name=name).all() if b.is_visible() and b.is_enabled()), None)
            if button is None:
                break
            print(f"  pressing button {button.inner_text().strip()!r}")
            button.click()
            page.wait_for_load_state("networkidle", timeout=30_000)
            time.sleep(3)
            if confirmed():
                break
        text = page.inner_text("body")
        browser.close()
        return text


def push(gateway: str, method: str, lines: list[str]) -> None:
    req = urllib.request.Request(gateway, data=("\n".join(lines) + "\n").encode(), method=method)
    urllib.request.urlopen(req, timeout=30).read()


def main() -> int:
    user = os.environ["USER_NAME"]
    gateway = f"{os.environ['PUSHGATEWAY']}/metrics/job/bank-reconfirm-{user}"
    creds = json.loads(os.environ["CREDENTIALS"]).get(user, {})
    now = datetime.now(timezone.utc)
    expiry, ok = [], 1
    try:
        gc = GoCardless(creds["gocardless_secret_id"], creds["gocardless_secret_key"])
        for inst, agreement, c in consents(gc):
            p = plan(c, now)
            print(f"{inst}: accepted {c.accepted:%Y-%m-%d}, valid {c.valid_days}d, last reconfirmed {c.reconfirmed}, deadline {p.deadline:%Y-%m-%d %H:%M}, act {p.act}")
            if p.act:
                rec = gc.call("POST", f"/agreements/enduser/{agreement}/reconfirm/", {})

                def confirmed() -> bool:
                    when = last_reconfirmed(gc.reconfirmation(agreement))
                    return when is not None and when >= p.deadline - WINDOW

                text = press_reconfirm(rec["reconfirmation_url"], confirmed)
                if confirmed():
                    p = plan(Consent(c.accepted, c.valid_days, last_reconfirmed(gc.reconfirmation(agreement))), now)
                    print(f"  reconfirmed, next deadline {p.deadline:%Y-%m-%d %H:%M}")
                else:
                    ok = 0
                    print(f"  NOT reconfirmed. Open this link by hand before {rec['url_valid_to']}: {rec['reconfirmation_url']}")
                    print("  page text:\n" + text[:3000])
            # "reconfirm": this job renews it. "relink": the 730 days are up and
            # only the holder's bank login renews it.
            action = "reconfirm" if p.deadline < c.accepted + timedelta(days=c.valid_days) else "relink"
            expiry.append(f'bank_sync_consent_expiry_timestamp{{institution="{inst}",action="{action}"}} {int(p.deadline.timestamp())}')
    except Exception as e:  # report every failure through the metric, never silently
        print(f"ERROR {type(e).__name__}: {e}", file=sys.stderr)
        ok = 0
        expiry = []

    result = [
        "# TYPE bank_reconfirm_success gauge",
        f"bank_reconfirm_success {ok}",
    ]
    if ok or expiry:
        # PUT replaces the group, so institutions that lost the flag drop out.
        push(gateway, "PUT", ["# TYPE bank_sync_consent_expiry_timestamp gauge", *expiry, *result])
    else:
        # POST keeps the previous expiry series, so a failed run cannot hide them.
        push(gateway, "POST", result)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
