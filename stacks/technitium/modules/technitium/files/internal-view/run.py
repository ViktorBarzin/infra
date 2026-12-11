"""One run of the internal-view-sync CronJob (ADR-0047).

octoDNS reads the Public view from Cloudflare, the InternalView processor maps
it, and octoDNS writes the difference to the Technitium primary over RFC 2136.
The result goes to the Pushgateway:

  internal_view_sync_status  0 ok, 1 failed, 2 refused an unsafe plan
  internal_view_sync_changes records changed by this run
  internal_view_sync_last_success  unix time of the last successful run

Environment: CONFIG (octoDNS config path), DOIT=1 to apply (else plan only),
FORCE=1 to apply a plan that octoDNS calls unsafe, PUSHGATEWAY (URL; unset
skips the push).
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
    status, changes = FAILED, 0
    try:
        manager = Manager(os.environ["CONFIG"])
        changes = manager.sync(dry_run=not doit, force=force)
        status = OK
        logging.info("run done: %d changes, applied=%s", changes, doit)
    except UnsafePlan as err:
        status = UNSAFE
        logging.error("refused an unsafe plan, nothing changed: %s", err)
    except Exception:
        logging.exception("run failed, nothing more applied")
    if doit:
        push(status, changes)
    return status


if __name__ == "__main__":
    sys.exit(main())
