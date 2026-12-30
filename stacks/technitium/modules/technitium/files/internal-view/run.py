"""One run of the internal-view-sync Loop task (ADR-0047, stacks/technitium loop.tf).

octoDNS reads the Public view from Cloudflare, the InternalView processor maps
it, and octoDNS writes the difference to the Technitium primary over RFC 2136.
The result goes to the Pushgateway:

  internal_view_sync_status  0 ok, 1 failed, 2 refused an unsafe plan
  internal_view_sync_changes records changed by this run
  internal_view_sync_last_success  unix time of the last successful run

A run that fails for any reason other than an unsafe plan is retried every
RETRY_DELAY seconds until RETRY_SECONDS have passed. The primary is a single
pod: a node reboot (kured) or a reschedule takes it away for minutes, and the
AXFR then gets "connection refused". One attempt per hourly run turned each
such outage into a failed Job and a CronJobFailingRepeatedly alert (02:20 UTC
on 2026-12-12, the primary down 02:15-02:26 while kured rebooted k8s-node5).
Every attempt plans from the zone as it is then, so a retry after a partial
write is safe. An unsafe plan is never retried: it needs a person.

Environment: CONFIG (octoDNS config path), DOIT=1 to apply (else plan only),
FORCE=1 to apply a plan that octoDNS calls unsafe, PUSHGATEWAY (URL; unset
skips the push), RETRY_SECONDS (default 900), RETRY_DELAY (default 30).
"""

import logging
import os
import sys
import time

import requests
from octodns.manager import Manager
from octodns.provider.plan import UnsafePlan

OK, FAILED, UNSAFE = 0, 1, 2


def push(status: int, changes: int) -> None:
    url = os.environ.get("PUSHGATEWAY")
    if not url:
        return
    lines = [
        f"internal_view_sync_status {status}",
        f"internal_view_sync_changes {changes}",
    ]
    if status == OK:
        lines.append(f"internal_view_sync_last_success {int(time.time())}")
    try:
        requests.post(
            f"{url}/metrics/job/internal-view-sync",
            data="\n".join(lines) + "\n",
            timeout=10,
        ).raise_for_status()
    except requests.RequestException as err:
        logging.warning("pushgateway push failed: %s", err)


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s %(message)s")
    doit = os.environ.get("DOIT") == "1"
    force = os.environ.get("FORCE") == "1"
    retry_seconds = float(os.environ.get("RETRY_SECONDS", "900"))
    retry_delay = float(os.environ.get("RETRY_DELAY", "30"))
    give_up_at = time.monotonic() + retry_seconds
    status, changes, attempt = FAILED, 0, 0
    while True:
        attempt += 1
        try:
            manager = Manager(os.environ["CONFIG"])
            changes = manager.sync(dry_run=not doit, force=force)
            status = OK
            logging.info(
                "run done: %d changes, applied=%s, attempt %d", changes, doit, attempt
            )
            break
        except UnsafePlan as err:
            status = UNSAFE
            logging.error("refused an unsafe plan, nothing changed: %s", err)
            break
        except Exception:
            if time.monotonic() + retry_delay > give_up_at:
                logging.exception(
                    "run failed on attempt %d, giving up, nothing more applied", attempt
                )
                break
            logging.exception(
                "attempt %d failed, retrying in %.0fs", attempt, retry_delay
            )
            time.sleep(retry_delay)
    if doit:
        push(status, changes)
    return status


if __name__ == "__main__":
    sys.exit(main())
