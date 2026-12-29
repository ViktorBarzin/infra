"""Real writes against Kyverno's cloud-edge-sign-in, for cloud-access.test.sh.

Usage: python3 sign_in_probe.py <dump dir>

Run by dump.sh while a Project Cloud's modules wrote is in the cluster, so
each App's Deployment app-<app> exists. The guard skips server-side dry
runs (a dry run persists nothing, and the provider plans manifests with
one), so these are real writes as the reconciler (KUBE_CONFIG_PATH); a
refused write changes nothing, and an admitted one only rewrites a
ConfigMap the test destroys next. For each edge ConfigMap edge-<app>:

  - App pods not labelled app or oidc (signIn edge, or none): the
    pass-through Caddyfile labelled app must be refused, since its App
    Deployment says the edge's oauth2-proxy signs people in;
  - App pods labelled app or oidc: the ConfigMap written again as it is
    must be admitted, and labelled with the other of the two refused;

and once per namespace a pass-through ConfigMap edge-ghost labelled app,
for an App with no Deployment, must be refused.

Writes sign-in-probe.tsv into the dump dir, one line per write:
    <expect: ok|refused>  <got: ok|refused>  <what>  <output>
"""

import copy
import json
import os
import pathlib
import subprocess
import sys

dump = pathlib.Path(sys.argv[1])
ns = os.environ["CLOUD_NAMESPACE"]
LABEL = "cloud.viktorbarzin.me/sign-in"
SELF = ["app", "oidc"]
CADDY = "Caddyfile"
rows = []


def kubectl(kubeconfig, *args, stdin=None):
    p = subprocess.run(["kubectl", "--kubeconfig", kubeconfig, *args], input=stdin, capture_output=True, text=True)
    return p.returncode, (p.stdout + p.stderr).strip().replace("\n", " ").replace("\t", " ")


def admin(*args):
    return kubectl(os.environ["ADMIN_KUBECONFIG"], *args)


def write(verb, obj, expect, what):
    code, out = kubectl(os.environ["KUBE_CONFIG_PATH"], verb, "-f", "-", stdin=json.dumps(obj))
    rows.append((expect, "ok" if code == 0 else "refused", what, out))
    return code == 0


def passthrough(text, app):
    # As variants.py: drop the /oauth2/* route and the sign-in check, keep
    # the header deletes and the App leg.
    start = text.find("\t\treverse_proxy /oauth2/* ")
    end = text.find(f"\t\treverse_proxy app-{app}.")
    return text if start < 0 or end < 0 else text[:start] + text[end:]


def labels_of(metadata):
    return metadata.get("labels") or {}


objects = json.loads((dump / "objects.json").read_text())["items"]
deployments = {o["metadata"]["name"]: o for o in objects if o["kind"] == "Deployment"}
configs = [o for o in objects if o["kind"] == "ConfigMap" and o["metadata"]["name"].startswith("edge-")]

for cm in configs:
    app = cm["metadata"]["name"][len("edge-"):]
    d = deployments.get(f"app-{app}")
    if d is None:
        continue
    pod_mode = labels_of(d["spec"]["template"]["metadata"]).get(LABEL, "")
    code, live = admin("get", "configmap", cm["metadata"]["name"], "-n", ns, "-o", "json")
    if code != 0:
        rows.append(("ok", "refused", f"read edge-{app}", live))
        continue
    live = json.loads(live)
    if pod_mode in SELF:
        write("replace", live, "ok", f"edge-{app} (App pods labelled {pod_mode}) written again as it is")
        other = copy.deepcopy(live)
        other["metadata"]["labels"][LABEL] = next(m for m in SELF if m != pod_mode)
        write("replace", other, "refused", f"edge-{app} relabelled {other['metadata']['labels'][LABEL]} while its App pods are labelled {pod_mode}")
    else:
        text = passthrough(live["data"][CADDY], app)
        if text == live["data"][CADDY]:
            continue
        pt = copy.deepcopy(live)
        pt["data"][CADDY] = text
        pt["metadata"].setdefault("labels", {})[LABEL] = "app"
        write("replace", pt, "refused", f"edge-{app} as a pass-through edge labelled app while its App pods are labelled {pod_mode or 'nothing'}")

# An App with no Deployment: a pass-through edge made from the first edge
# ConfigMap, renamed.
for cm in configs:
    app = cm["metadata"]["name"][len("edge-"):]
    text = passthrough(cm["data"][CADDY], app)
    if f"reverse_proxy app-{app}." not in text:
        continue
    ghost = {"apiVersion": "v1", "kind": "ConfigMap",
             "metadata": {"name": "edge-ghost", "namespace": ns, "labels": dict(labels_of(cm["metadata"]), **{LABEL: "app", "cloud.viktorbarzin.me/service": "ghost"})},
             "data": {CADDY: text.replace(f"app-{app}.", "app-ghost.").replace(f"auth-{app}.", "auth-ghost.")}}
    if write("create", ghost, "refused", "a pass-through edge-ghost labelled app, with no Deployment app-ghost"):
        admin("delete", "configmap", "edge-ghost", "-n", ns)
    break

with open(dump / "sign-in-probe.tsv", "w") as f:
    for r in rows:
        f.write("\t".join(r) + "\n")
