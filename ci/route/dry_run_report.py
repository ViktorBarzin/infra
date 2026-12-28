#!/usr/bin/env python3
"""Compare ci-route's dry-run decisions with the relay pipelines' for the same pushes.

The cut-over gate (docs/runbooks/ci-route.md, "Cut-over from the dry run"):
for every push to a listed repo since <since>, the workflows ci-route would
start must be the route steps the repo's relay ran, and the place it would
build (GitHub's runners or the homelab's) the place infra's ci-route
pipeline sent it.

    python3 ci/route/dry_run_report.py 2026-12-28T16:37:00Z

Needs `vault login` (secret/ci/global woodpecker_api_token) and the homelab
CLI (Loki). WOODPECKER_API defaults to https://ci.viktorbarzin.me/api; for many
pushes use a port-forward (kubectl -n woodpecker port-forward
svc/woodpecker-server 18000:80, WOODPECKER_API=http://127.0.0.1:18000/api),
since the public ingress answers 429 after about 200 calls. Deleted at the
cut-over, with the relays.
"""

import base64
import datetime
import json
import os
import pathlib
import subprocess
import sys
import time
import urllib.error
import urllib.request

WP = os.environ.get("WOODPECKER_API", "https://ci.viktorbarzin.me/api")
REPOS = pathlib.Path(__file__).resolve().parents[2] / "stacks/ci-route/repos.txt"


def main(since):
    t0 = datetime.datetime.fromisoformat(since.replace("Z", "+00:00")).timestamp()
    token = subprocess.check_output(["vault", "kv", "get", "-field=woodpecker_api_token", "secret/ci/global"], text=True).strip()

    def wp(path):
        req = urllib.request.Request(WP + path, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read())

    def loki(needle):
        minutes = int((time.time() - t0) / 60) + 1
        out = subprocess.run(["homelab", "logs", "query", '{namespace="ci-route"} |= "' + needle + '"',
                              "--since", f"{minutes}m", "--limit", "5000", "--json"],
                             capture_output=True, text=True, check=True).stdout
        rows = []
        for stream in json.loads(out)["data"]["result"]:
            for _, line in stream["values"]:
                try:
                    rows.append(json.loads(line))
                except ValueError:
                    pass
        return rows

    listed = {line.split("#")[0].strip().lower() for line in REPOS.read_text().splitlines()} - {""}

    # ci-route's side: one push line per delivery, one route line per route. A
    # commit can be pushed twice (a branch, then a tag a build makes), so the
    # ref is part of the key.
    svc = {}
    for m in loki('\\"event\\": \\"push\\"'):
        if m.get("event") == "push" and m["repo"] in listed:
            svc[(m["repo"], m["after"], m["ref"])] = m
    target = {}
    for m in loki('\\"event\\": \\"route\\"'):
        if m.get("event") == "route" and m.get("origin") == "push":
            for sha in m.get("shas") or []:
                target[(m["repo"], sha, m["workflow"])] = (m.get("detail") or "").replace("target ", "").split(";")[0]

    # The relays' side: each listed repo's GitHub-mirror registration.
    relay = {}
    for full in sorted(listed):
        try:
            r = wp(f"/repos/lookup/ViktorBarzin/{full.split('/')[1]}")
        except urllib.error.HTTPError:
            continue
        for p in wp(f"/repos/{r['id']}/pipelines?perPage=50"):
            if p["created"] < t0 or p["event"] not in ("push", "tag"):
                continue
            d = wp(f"/repos/{r['id']}/pipelines/{p['number']}")
            steps = [c for w in d.get("workflows") or [] for c in w.get("children") or []]
            relay[(full, p["commit"], p["ref"])] = sorted(s["name"] for s in steps if s["state"] != "skipped" and s["name"].endswith((".yml", ".yaml")))

    # Where infra's ci-route pipelines sent each relay route.
    went = {}
    for page in (1, 2, 3):
        for p in wp(f"/repos/1/pipelines?event=manual&perPage=100&page={page}"):
            v = p.get("variables") or {}
            if p["created"] < t0 or v.get("PIPELINE") != "ci-route":
                continue
            d = wp(f"/repos/1/pipelines/{p['number']}")
            step = next((c for w in d.get("workflows") or [] for c in w.get("children") or [] if c["name"] == "route"), None)
            text = ""
            if step:
                text = " ".join(base64.b64decode(x.get("data") or "").decode(errors="replace")
                                for x in wp(f"/repos/1/logs/{p['number']}/{step['id']}"))
            if "-> homelab runner" in text or ("already building" in text and "homelab" in text):
                place = "homelab"
            elif "-> GitHub runners" in text:
                place = "hosted"
            else:
                place = "already-building" if "already building" in text else p["status"]
            went.setdefault((v.get("ROUTE_REPO", "").split("/")[-1].lower(), v.get("ROUTE_WORKFLOW")), []).append(place)

    agree = differ = 0
    for key in sorted(set(svc) | set(relay), key=lambda k: (svc.get(k) or {}).get("received", "")):
        m = svc.get(key)
        mine = sorted(d["workflow"] for d in (m or {}).get("decisions") or [] if d["start"]) if m else None
        theirs = relay.get(key, [])
        same = mine == theirs or (m is None and not theirs)
        agree += same
        differ += not same
        places = []
        for wf in mine or []:
            relay_places = went.get((key[0].split("/")[1], wf), [])
            places.append(f"{wf}: ci-route {target.get((key[0], key[1], wf), '?')}, relay {'/'.join(relay_places) or '?'}")
        why = (m or {}).get("ignored") or ""
        print("OK  " if same else "DIFF", key[0].ljust(28), key[1][:8], key[2].replace("refs/heads/", "").ljust(14),
              "ci-route", mine if m else "(no push seen)",
              why, "relay", theirs, "; ".join(places))
    print(f"\n{agree} agree, {differ} differ, of {agree + differ} pushes to listed repos since {since}")
    return 1 if differ else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
