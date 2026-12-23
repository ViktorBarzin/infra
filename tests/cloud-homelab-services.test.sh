#!/usr/bin/env bash
# catalog.homelab-entry: checks the Homelab Service list infra publishes to
# Cloud (modules/cloud_homelab_services/lists.tf, ConfigMap
# cloud-homelab-services in stacks/cloud/homelab_services.tf) offline:
#
#   1. Cloud's own schema (homelabServiceListSchema in the cloud repo's
#      src/lib/homelab-services.ts, run by Bun) parses the JSON, so Cloud
#      never answers homelab_services_unavailable for infra's document.
#   2. Every Homelab Service entry gives its name (a Cloud name), a
#      description, a kind (cluster, lan, tailnet, mail or nfs), the
#      destinations it opens, the plain env it gives (env names Cloud
#      accepts) and optionally a Vault path with the env name for each key.
#      nfs entries open no destination and name a share on the NFS server;
#      the others open at least one. A tailnet entry names its tag, control
#      destination, in-cluster login URL and the API server's destination.
#   3. The LAN pool rules (Cloud spec 001-grants, BD13): each cloud_lan
#      address is in VLAN 20 (10.0.20.0/24), inside MetalLB's address range
#      in stacks/metallb (in no other pool's range once that stack builds
#      pool cloud-lan from cloud_lan), and named by no other stack; each
#      source is an explicit LAN subnet that overlaps neither the pod range
#      10.10.0.0/16 nor the service range 10.96.0.0/12.
#   4. The values lists.tf repeats from config.tfvars (nfs_server, public_ip,
#      public_ipv6) still agree with it; no zone is the base domain zone
#      (D35); every DNS-only host is under it; Vault paths name a path under
#      secret/, not a wildcard or Cloud's own secret/cloud tree; each Vault
#      role is bound to one Project and Service.
#
# The cloud code is read from CLOUD_REPO (a checkout with
# src/lib/homelab-services.ts), else ~/code/cloud. Needs tofu, python3 and
# Bun 1.4.3+ (/usr/local/bin/bun, or BUN).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
BUN="${BUN:-/usr/local/bin/bun}"
CLOUD_REPO="${CLOUD_REPO:-$HOME/code/cloud}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ ! -f "$CLOUD_REPO/src/lib/homelab-services.ts" ] || [ ! -f "$CLOUD_REPO/src/lib/project-file.ts" ]; then
  echo "FAIL: no src/lib/homelab-services.ts in $CLOUD_REPO; set CLOUD_REPO to a cloud checkout that has it"
  exit 1
fi
[ -x "$BUN" ] || { echo "FAIL: no Bun at $BUN; set BUN"; exit 1; }

# lists.tf holds only locals, so tofu console reads it offline.
mkdir -p "$TMP/lists"
cp "$HERE/modules/cloud_homelab_services/lists.tf" "$TMP/lists/" \
  || { echo "FAIL: modules/cloud_homelab_services/lists.tf is missing"; exit 1; }
if ! (cd "$TMP/lists" && echo 'jsonencode({json = local.cloud_homelab_services_json, nfs_server = local.cloud_nfs_server, lan = local.cloud_lan})' \
    | tofu console >"$TMP/lists.raw" 2>"$TMP/lists.err"); then
  echo "FAIL: tofu console could not evaluate modules/cloud_homelab_services/lists.tf (it must hold only locals)"
  cat "$TMP/lists.err"
  exit 1
fi
python3 -c 'import json, sys; d = json.loads(json.loads(open(sys.argv[1]).read())); open(sys.argv[2], "w").write(d["json"])' \
  "$TMP/lists.raw" "$TMP/homelab-services.json" || { echo "FAIL: tofu console output is not JSON"; exit 1; }

FAILS=0

# 1 and part of 2: Cloud's own schema and rules, from the cloud repo.
cat >"$TMP/parse.ts" <<EOF
import { readFileSync } from "node:fs";
import { homelabServiceListSchema } from "$CLOUD_REPO/src/lib/homelab-services.ts";
import { ENV_KEY_PATTERN, isCloudName } from "$CLOUD_REPO/src/lib/project-file.ts";

const raw: unknown = JSON.parse(readFileSync(process.argv[2] ?? "", "utf8"));
const parsed = homelabServiceListSchema.safeParse(raw);
if (!parsed.success) {
	console.log("FAIL - catalog.homelab-entry: Cloud's homelabServiceListSchema refuses the list:");
	for (const issue of parsed.error.issues) console.log("  " + issue.path.join(".") + ": " + issue.message);
	process.exit(1);
}
const bad: string[] = [];
const list = parsed.data;
for (const s of list.homelabServices) {
	if (!isCloudName(s.name)) bad.push("Homelab Service name " + s.name + " is not a Cloud name");
	const envNames = [...Object.keys(s.env), ...Object.keys(s.credentials?.env ?? {})];
	for (const key of envNames) if (!ENV_KEY_PATTERN.test(key)) bad.push(s.name + ": env name " + key + " is not one Cloud accepts");
	if (new Set(envNames).size !== envNames.length) bad.push(s.name + ": an env name is both plain and a credential");
}
for (const r of list.vaultRoles) {
	if (!isCloudName(r.project) || !isCloudName(r.service)) bad.push("Vault role " + r.name + " is bound to " + r.project + "/" + r.service + ", not a Project and a Service name");
}
if (bad.length > 0) {
	for (const b of bad) console.log("FAIL - catalog.homelab-entry: " + b);
	process.exit(1);
}
console.log("ok   - catalog.homelab-entry: Cloud's schema parses the list (" + list.homelabServices.length + " Homelab Services); names and env names pass Cloud's rules");
EOF
(cd "$CLOUD_REPO" && "$BUN" "$TMP/parse.ts" "$TMP/homelab-services.json") || FAILS=$((FAILS + 1))

# 2 to 4: the entry rules and the rules infra owns.
python3 - "$TMP/homelab-services.json" "$HERE" <<'PY' || FAILS=$((FAILS + 1))
import ipaddress, json, pathlib, re, sys

doc = json.loads(pathlib.Path(sys.argv[1]).read_text())
root = pathlib.Path(sys.argv[2])
bad = []
name = "catalog.homelab-entry"

KINDS = {"cluster", "lan", "tailnet", "mail", "nfs"}
PORT_RANGE = re.compile(r"^(\d+):(\d+)$")

def port_ok(p):
    if isinstance(p, bool):
        return False
    if isinstance(p, int):
        return 1 <= p <= 65535
    m = PORT_RANGE.match(p) if isinstance(p, str) else None
    return bool(m) and 1 <= int(m[1]) < int(m[2]) <= 65535

def destination_problem(d):
    keys = set(d)
    if keys == {"namespace", "podSelector", "ports"}:
        if not d["namespace"] or not d["podSelector"]:
            return "an in-cluster destination needs a namespace and a pod selector"
    elif keys == {"nets", "ports"}:
        if not d["nets"]:
            return "an address destination needs at least one net"
        for n in d["nets"]:
            try:
                ipaddress.ip_network(n, strict=True)
            except ValueError:
                return f"{n!r} is not a network"
    else:
        return f"a destination is either namespace, podSelector and ports, or nets and ports; this one has {sorted(keys)}"
    if not d["ports"] or not all(port_ok(p) for p in d["ports"]):
        return f"ports {d['ports']} are not TCP ports or ranges"
    return None

def vault_path_problem(p):
    if not isinstance(p, str) or not re.fullmatch(r"[a-z0-9][a-z0-9_.-]*(/[a-z0-9][a-z0-9_.-]*)*", p):
        return f"Vault path {p!r} is not a plain path under secret/"
    if p == "cloud" or p.startswith("cloud/"):
        return f"Vault path {p!r} is Cloud's own tree"
    return None

tfvars = (root / "config.tfvars").read_text()
def tfvar(key):
    m = re.search(rf'^{key}\s*=\s*"([^"]+)"', tfvars, re.M)
    return m[1] if m else None

# 2. Entries.
names = [s.get("name") for s in doc["homelabServices"]]
if len(names) != len(set(names)):
    bad.append(f"Homelab Service names repeat: {names}")
for s in doc["homelabServices"]:
    n = s.get("name", "?")
    for field in ("name", "description", "kind", "destinations", "env", "credentials"):
        if field not in s:
            bad.append(f"{n}: no {field}")
    if not s.get("description"):
        bad.append(f"{n}: empty description")
    kind = s.get("kind")
    if kind not in KINDS:
        bad.append(f"{n}: kind {kind!r} is not one of {sorted(KINDS)}")
    dests = s.get("destinations", [])
    for d in dests:
        p = destination_problem(d)
        if p:
            bad.append(f"{n}: {p}")
    if kind == "nfs":
        if dests:
            bad.append(f"{n}: an nfs entry opens no destination (the kubelet mounts it)")
        nfs = s.get("nfs") or {}
        if nfs.get("server") != tfvar("nfs_server"):
            bad.append(f"{n}: NFS server {nfs.get('server')!r} is not config.tfvars nfs_server {tfvar('nfs_server')!r}")
        if not re.fullmatch(r"/srv/nfs/[a-z0-9][a-z0-9._-]*", nfs.get("share", "")):
            bad.append(f"{n}: share {nfs.get('share')!r} is not one directory under /srv/nfs")
        if not isinstance(nfs.get("readOnly"), bool):
            bad.append(f"{n}: nfs.readOnly must be true or false")
    elif not dests:
        bad.append(f"{n}: a {kind} entry must open at least one destination")
    if kind != "nfs" and "nfs" in s:
        bad.append(f"{n}: only an nfs entry has nfs")
    if kind == "tailnet":
        t = s.get("tailnet") or {}
        if not str(t.get("tag", "")).startswith("tag:"):
            bad.append(f"{n}: a tailnet entry names its tag:<name>")
        p = destination_problem(t.get("control") or {})
        if p:
            bad.append(f"{n}: tailnet control: {p}")
        elif t["control"] not in dests:
            bad.append(f"{n}: the tailnet control destination is not among the entry's destinations")
        # The tailnet container logs in at loginServer, inside the cluster,
        # and keeps its node state in a Secret through the API server.
        if not re.fullmatch(r"http://[a-z0-9.-]+\.svc\.cluster\.local:[0-9]+", str(t.get("loginServer", ""))):
            bad.append(f"{n}: a tailnet entry names its control server's in-cluster loginServer (http://<service>.<namespace>.svc.cluster.local:<port>)")
        p = destination_problem(t.get("apiServer") or {})
        if p:
            bad.append(f"{n}: tailnet apiServer: {p}")
    elif "tailnet" in s:
        bad.append(f"{n}: only a tailnet entry has tailnet")
    if kind == "lan":
        for d in dests:
            if "nets" not in d:
                bad.append(f"{n}: a lan entry's destinations are addresses")
    if not isinstance(s.get("env"), dict) or not all(isinstance(v, str) for v in s.get("env", {}).values()):
        bad.append(f"{n}: env is a map of names to strings")
    c = s.get("credentials")
    if c is not None:
        p = vault_path_problem(c.get("path"))
        if p:
            bad.append(f"{n}: {p}")
        if not c.get("env") or not all(isinstance(k, str) and k for k in c["env"].values()):
            bad.append(f"{n}: credentials map each env name to a Vault key")

# 3. LAN pool rules (BD13).
metallb = (root / "stacks/metallb/modules/metallb/main.tf").read_text()
pools = [(ipaddress.ip_address(a), ipaddress.ip_address(b))
         for a, b in re.findall(r'"(\d+\.\d+\.\d+\.\d+)-(\d+\.\d+\.\d+\.\d+)"', metallb)]
pools += [(n.network_address, n.broadcast_address)
          for n in (ipaddress.ip_network(c) for c in re.findall(r'"(\d+\.\d+\.\d+\.\d+/\d+)"', metallb))]
vlan20 = ipaddress.ip_network("10.0.20.0/24")
own = (root / "modules/cloud_homelab_services/lists.tf").resolve()
others = [p for p in (root / "stacks").rglob("*.tf") if "metallb" not in p.parts and p.resolve() != own]
for a in doc["lan"]["addresses"]:
    ip = ipaddress.ip_address(a)
    if ip not in vlan20:
        bad.append(f"LAN address {a} is not in VLAN 20 (10.0.20.0/24)")
    # Today one MetalLB pool holds 10.0.20.200-220 and cloud_lan's addresses
    # sit inside it. Once stacks/metallb builds pool cloud-lan from cloud_lan
    # (I10), no other pool's literal range may hold them.
    in_literal_pool = any(lo <= ip <= hi for lo, hi in pools)
    if "cloud_lan" in metallb and in_literal_pool:
        bad.append(f"LAN address {a} is still in another MetalLB pool's range in stacks/metallb")
    if "cloud_lan" not in metallb and not in_literal_pool:
        bad.append(f"LAN address {a} is outside MetalLB's ranges in stacks/metallb")
    pat = re.compile(rf"(?<![\d.]){re.escape(a)}(?![\d])")
    holders = [str(p.relative_to(root)) for p in others if pat.search(p.read_text())]
    if holders:
        bad.append(f"LAN address {a} is already named by {holders}")
if len(doc["lan"]["addresses"]) != len(set(doc["lan"]["addresses"])):
    bad.append("LAN addresses repeat")
cluster_ranges = [ipaddress.ip_network("10.10.0.0/16"), ipaddress.ip_network("10.96.0.0/12")]
for src in doc["lan"]["sources"]:
    try:
        net = ipaddress.ip_network(src, strict=True)
    except ValueError:
        bad.append(f"LAN source {src!r} is not a network")
        continue
    if not net.is_private:
        bad.append(f"LAN source {src} is not a private network")
    if net.prefixlen < 16:
        bad.append(f"LAN source {src} is wider than a /16; name the LAN subnets one by one")
    for r in cluster_ranges:
        if net.overlaps(r):
            bad.append(f"LAN source {src} overlaps the cluster range {r}")

# 4. Values repeated from config.tfvars, zones, hosts, Vault.
if doc["home"]["ipv4"] != tfvar("public_ip"):
    bad.append(f"home.ipv4 {doc['home']['ipv4']} is not config.tfvars public_ip {tfvar('public_ip')}")
if doc["home"]["ipv6"] is not None and doc["home"]["ipv6"] != tfvar("public_ipv6"):
    bad.append(f"home.ipv6 {doc['home']['ipv6']} is not config.tfvars public_ipv6 {tfvar('public_ipv6')}")
for z in doc["zones"]:
    if z["zone"] == "viktorbarzin.me" or z["zone"].endswith(".viktorbarzin.me"):
        bad.append(f"zone {z['zone']} is the base domain zone, which Cloud never holds (D35)")
for h in doc["dnsOnlyHosts"]:
    if not h.endswith(".viktorbarzin.me"):
        bad.append(f"DNS-only host {h} is not under the base domain")
for v in doc["vaultPaths"]:
    p = vault_path_problem(v.get("path"))
    if p:
        bad.append(p)
roles = [r["name"] for r in doc["vaultRoles"]]
if len(roles) != len(set(roles)):
    bad.append(f"Vault role names repeat: {roles}")
bound = [(r["project"], r["service"]) for r in doc["vaultRoles"]]
if len(bound) != len(set(bound)):
    bad.append("two Vault roles are bound to one Project and Service")
for r in doc["vaultRoles"]:
    if r["tokenTtlSeconds"] <= 0 or r["authPath"] != "kubernetes":
        bad.append(f"Vault role {r['name']}: auth path kubernetes and a positive token TTL")
for c in doc["clusterRoles"]:
    p = destination_problem(c["apiServer"])
    if p or "nets" not in c["apiServer"]:
        bad.append(f"cluster role {c['name']}: the API server is an address destination ({p})")

for b in bad:
    print(f"FAIL - {name}: {b}")
if bad:
    sys.exit(1)
print(f"ok   - {name}: every entry has name, description, kind, destinations, env and optional credentials; "
      f"LAN addresses {doc['lan']['addresses']} and sources {doc['lan']['sources']} keep the pool rules; "
      "repeated config.tfvars values agree")
PY

if [ "$FAILS" -gt 0 ]; then
  echo "FAIL: $FAILS check(s)"
  exit 1
fi
echo "PASS: cloud-homelab-services"
