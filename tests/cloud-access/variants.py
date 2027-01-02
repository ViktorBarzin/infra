"""Variants of the objects Cloud's modules really wrote, for cloud-access.test.sh.

Usage: python3 variants.py <dump dir> <out dir> <target namespace> [admitted-only]

TAILNET_IMAGE in the environment is infra's tailnet container pin
(access_rules.tf local.cloud_tailnet); without it the tailnet cases are
left out. OAUTH2_PROXY_SHARED is infra's oauth2-proxy pin on the shared
client (local.cloud_oauth2_proxy: args_private, args_public, emails_dir),
from which the shape before the cloud repo's spec 002-app-sign-in is built
when Cloud renders each App's own client; SIGN_IN is
local.cloud_authentik_sign_in (host, address). BASELINE_NS names a managed namespace with Pod Security
baseline for the root and capability cases (default p-base).

Reads namespace.json and objects.json (dump.sh), strips what the API server
added, moves every namespaced object into <target namespace>, and writes one
JSON file per case into <out dir> plus cases.tsv, one line per case:

    <file>  <who: kr|ka>  <expect: ok, or a regex the refusal must match>  <what>

kr is the reconciler, ka is admin. Each object as rendered must be admitted;
each variant changes one thing the M2 contract forbids and must be refused
with that rule's message. The test sends every case as a server-side dry run.

admitted-only writes only the cases that must be admitted: the namespace,
every rendered object, and a pod made from each Deployment's template. The
test uses it for Cloud's snapshot fixtures, which need not hold every kind
(a Postgres-only Project has no Deployment).
"""

import copy
import json
import os
import pathlib
import sys

dump, out, target = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
admitted_only = sys.argv[4:] == ["admitted-only"]
out.mkdir(parents=True, exist_ok=True)

namespace = json.loads((dump / "namespace.json").read_text())
SOURCE_NS = namespace["metadata"]["name"]
objects = json.loads((dump / "objects.json").read_text())["items"]

SERVER_FIELDS = ["uid", "resourceVersion", "creationTimestamp", "managedFields", "generation", "selfLink", "ownerReferences"]
SERVER_ANNOTATIONS = ["deployment.kubernetes.io/revision"]
COMPONENT = "cloud.viktorbarzin.me/component"
EDGE = "edge"
SERVICE = "cloud.viktorbarzin.me/service"

cases = []


def pod_specs(o):
    """The pod specs of a Pod, Deployment, Job or CronJob."""
    return {"Pod": lambda: [o["spec"]], "Deployment": lambda: [o["spec"]["template"]["spec"]],
            "Job": lambda: [o["spec"]["template"]["spec"]],
            "CronJob": lambda: [o["spec"]["jobTemplate"]["spec"]["template"]["spec"]]}.get(o["kind"], lambda: [])()


def follow_images(o, src, dst):
    """A Project's own build follows its objects to another namespace.

    Cloud builds a Project's images as ghcr.io/viktorbarzin/cloud-<project>_<app>,
    and cloud_pod_rules admits that prefix only in p-<project> (BD19 of the
    cloud repo's spec 003-app-sources), so a move renames the Project.
    """
    for s in pod_specs(o):
        for c in s.get("containers", []) + s.get("initContainers", []):
            c["image"] = c["image"].replace(f"/cloud-{src[2:]}_", f"/cloud-{dst[2:]}_", 1)


def clean(obj):
    o = copy.deepcopy(obj)
    o.pop("status", None)
    md = o["metadata"]
    for f in SERVER_FIELDS:
        md.pop(f, None)
    anns = md.get("annotations") or {}
    for a in SERVER_ANNOTATIONS:
        anns.pop(a, None)
    if not anns:
        md.pop("annotations", None)
    if o["kind"] == "Service":
        for f in ["clusterIP", "clusterIPs"]:
            o["spec"].pop(f, None)
    # The edge's Caddyfile names its App's Service by namespace, and the
    # oauth2-proxy's args name its edge Service by namespace; the policies
    # check both against the namespace, so follow the move.
    if o["kind"] == "ConfigMap" and md["name"].startswith("edge-"):
        o["data"]["Caddyfile"] = o["data"]["Caddyfile"].replace(f".{SOURCE_NS}.svc.", f".{target}.svc.")
    if o["kind"] == "Deployment":
        for c in o["spec"]["template"]["spec"]["containers"]:
            if "args" in c:
                c["args"] = [a.replace(f".{SOURCE_NS}.svc.", f".{target}.svc.") for a in c["args"]]
    if o["kind"] != "Namespace":
        md["namespace"] = target
        follow_images(o, SOURCE_NS, target)
    return o


def case(name, who, expect, what, obj):
    path = out / f"{len(cases):03d}-{name}.json"
    path.write_text(json.dumps(obj))
    cases.append((path.name, who, expect, what))


def of_kind(kind, **labels):
    found = [clean(o) for o in objects if o["kind"] == kind and all(o["metadata"].get("labels", {}).get(k) == v for k, v in labels.items())]
    return sorted(found, key=lambda o: o["metadata"]["name"])


def one(kind, name):
    found = [clean(o) for o in objects if o["kind"] == kind and o["metadata"]["name"] == name]
    assert len(found) == 1, f"{kind} {name}: found {len(found)}"
    return found[0]


def as_pod(d, name):
    return {
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {"name": name, "namespace": target, "labels": d["spec"]["template"]["metadata"]["labels"],
                     "annotations": d["spec"]["template"]["metadata"].get("annotations", {})},
        "spec": copy.deepcopy(d["spec"]["template"]["spec"]),
    }


def finish():
    with open(out / "cases.tsv", "w") as f:
        for c in cases:
            f.write("\t".join(c) + "\n")
    # What the real apply produced, for the test's own checks.
    summary = {
        "deployments": sorted(o["metadata"]["name"] for o in objects if o["kind"] == "Deployment"),
        # A suspended App's Deployment runs 0 replicas, so it has no pod.
        "replicas": sum(o["spec"].get("replicas", 1) for o in objects if o["kind"] == "Deployment"),
        "pods": sorted(o["metadata"]["labels"].get("cloud.viktorbarzin.me/service", "") + "/" + o["metadata"]["labels"].get(COMPONENT, "") for o in objects if o["kind"] == "Pod"),
        "kinds": sorted({o["kind"] for o in objects}),
    }
    (out / "summary.json").write_text(json.dumps(summary))


def variant(obj, change):
    o = copy.deepcopy(obj)
    change(o)
    return o


# --- the namespace ------------------------------------------------------------
ns = clean(namespace)
ns["metadata"]["name"] = "p-variant"
ns["metadata"]["labels"].pop("kubernetes.io/metadata.name", None)
case("ns", "kr", "ok", "the rendered namespace (as p-variant)", ns)
if not admitted_only:
    # Grants (the cloud repo's spec 001-grants, I8): baseline for a
    # Project with a root or capability Grant, never privileged.
    case("ns-baseline", "kr", "ok", "namespace with Pod Security enforce=baseline (a root Grant)",
         variant(ns, lambda o: o["metadata"]["labels"].update({"pod-security.kubernetes.io/enforce": "baseline"})))
    case("ns-privileged", "kr", "must carry", "namespace with Pod Security enforce=privileged",
         variant(ns, lambda o: o["metadata"]["labels"].update({"pod-security.kubernetes.io/enforce": "privileged"})))
    for key in ["resource-governance/custom-quota", "resource-governance/custom-limitrange", "pod-security.kubernetes.io/enforce", "restart-group"]:
        case("ns-no-" + key.split("/")[-1], "kr", "must carry", f"namespace without {key}",
             variant(ns, lambda o, k=key: o["metadata"]["labels"].pop(k)))
    case("ns-extra-label", "kr", "may set only these namespace labels", "namespace with chrome-service.viktorbarzin.me/client=true",
         variant(ns, lambda o: o["metadata"]["labels"].update({"chrome-service.viktorbarzin.me/client": "true"})))

# --- every object as rendered, admitted --------------------------------------
KINDS = ["ConfigMap", "Service", "Deployment", "CronJob", "Ingress", "ResourceQuota", "LimitRange", "PodDisruptionBudget", "SecretStore", "ExternalSecret", "RoleBinding"]
MANAGED = {"cloud.viktorbarzin.me/managed": "true"}
for kind in KINDS:
    for o in of_kind(kind, **MANAGED):
        case(f"{kind.lower()}-{o['metadata']['name']}", "kr", "ok", f"rendered {kind} {o['metadata']['name']}", o)

if admitted_only:
    for d in of_kind("Deployment", **MANAGED):
        case(f"pod-of-{d['metadata']['name']}", "ka", "ok", f"a pod from the rendered {d['metadata']['name']} template", as_pod(d, f"rendered-{d['metadata']['name']}"))
    for cj in of_kind("CronJob", **MANAGED):
        t = cj["spec"]["jobTemplate"]["spec"]["template"]
        case(f"pod-of-{cj['metadata']['name']}", "ka", "ok", f"a pod from the rendered {cj['metadata']['name']} template",
             {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": f"rendered-{cj['metadata']['name']}", "namespace": target,
              "labels": t["metadata"]["labels"], "annotations": t["metadata"].get("annotations", {})}, "spec": copy.deepcopy(t["spec"])})
    finish()
    sys.exit(0)

# --- Deployments ----------------------------------------------------------------
apps = of_kind("Deployment", **{COMPONENT: "app"})
edges = of_kind("Deployment", **{COMPONENT: "edge"})
proxies = of_kind("Deployment", **{COMPONENT: "oauth2-proxy"})
assert apps and edges and proxies, "the render needs an App, its edge and its oauth2-proxy"
# menu is the public App, with a built image and a migrate init container;
# recipes the private one (tests/cloud-access/render.ts).
app = one("Deployment", "app-menu")
edge = one("Deployment", "edge-menu")
proxy = one("Deployment", "auth-recipes")
public_proxy = one("Deployment", "auth-menu")
assert [c["name"] for c in app["spec"]["template"]["spec"].get("initContainers", [])] == ["migrate"], "the public App runs its migrations as init container migrate"
# The public App has a healthCheckPath: its App container carries httpGet
# readiness, liveness and startup probes on the App port with no host, and
# the rendered Deployment (and a pod from it, below) must be admitted.
for probe in ["readinessProbe", "livenessProbe", "startupProbe"]:
    got = [c for c in app["spec"]["template"]["spec"]["containers"] if c["name"] == "app"][0].get(probe, {})
    assert got.get("httpGet", {}).get("path") == "/healthz" and "host" not in got["httpGet"], f"the public App's {probe} is httpGet /healthz with no host"
assert len(proxies) == 2, "every App has an oauth2-proxy, public or private"
assert all(c["name"] != "cookie-strip" for o in apps for c in o["spec"]["template"]["spec"]["containers"]), "the edge runs in its own pod"


def spec_of(o):
    return o["spec"]["template"]["spec"] if o["kind"] == "Deployment" else o["spec"]


def meta_of(o):
    return o["spec"]["template"]["metadata"] if o["kind"] == "Deployment" else o["metadata"]


def relabel(component):
    def f(o):
        for m in ([o["metadata"], o["spec"]["template"]["metadata"]] + ([{"labels": o["spec"]["selector"]["matchLabels"]}] if o["kind"] == "Deployment" else [])):
            m["labels"][COMPONENT] = component
    return f


def drop_component(o):
    o["spec"]["template"]["metadata"]["labels"].pop(COMPONENT)
    o["spec"]["selector"]["matchLabels"].pop(COMPONENT)
    o["metadata"]["labels"].pop(COMPONENT)


COMPONENT_MSG = "a pod is labelled cloud.viktorbarzin.me/component"
case("deploy-no-component", "kr", COMPONENT_MSG, "Deployment whose pods carry no component label", variant(proxy, drop_component))
case("deploy-component-other", "kr", COMPONENT_MSG, "Deployment whose pods are component=batch", variant(app, relabel("batch")))


def app_container_alone():
    """The App's container without its volume mounts, to add to another pod."""
    c = copy.deepcopy(app_c(spec_of(app)))
    c.pop("volumeMounts", None)
    return c


def init_container(s):
    c = s["containers"][0]
    s["initContainers"] = [{"name": "init", "image": c["image"], "securityContext": c.get("securityContext", {}), "resources": c.get("resources", {})}]


def migrate_container(s):
    """An init container as Cloud renders it: named migrate, the first container's image."""
    c = s["containers"][0]
    return {"name": "migrate", "image": c["image"], "args": ["entrypoints/migrate.js"],
            "securityContext": copy.deepcopy(c.get("securityContext", {})), "resources": copy.deepcopy(c.get("resources", {}))}


def init_of(s):
    return s["initContainers"][0]


def app_c(s):
    return [c for c in s["containers"] if c["name"] == "app"][0]


def probe_host(s):
    app_c(s)["livenessProbe"] = {"httpGet": {"host": "192.168.1.1", "path": "/", "port": 80}}


def probe_host_on(probe):
    """The App's own httpGet probe (healthCheckPath), pointed at a host."""
    def f(s):
        app_c(s)[probe]["httpGet"]["host"] = "192.168.1.1"
    return f


# A GPU Grant's pod (the cloud repo's spec 001-grants, I8): runtime class
# nvidia, the GPU node selector and toleration, priority class guest
# (Kyverno gives it to every Cloud pod, ADR-0066), and one container
# with one GPU and at most 4096 MiB of GPU memory.
GPU_SHAPE = "a GPU pod runs on runtime class nvidia"
GPU_POD = {"runtimeClassName": "nvidia", "nodeSelector": {"nvidia.com/gpu.present": "true"},
           "tolerations": [{"key": "nvidia.com/gpu", "operator": "Equal", "value": "true", "effect": "NoSchedule"}],
           "priorityClassName": "guest"}


def gpu(gpus="1", mem="850"):
    def f(s):
        s.update(copy.deepcopy(GPU_POD))
        app_c(s)["resources"]["limits"].update({"nvidia.com/gpu": gpus, "viktorbarzin.me/gpumem": mem})
    return f


def gpu_and(change):
    def f(s):
        gpu()(s)
        change(s)
    return f


# Pod-level rules, checked on the App Deployment and on a pod made from its
# template. Each: name, change, expected message.
POD_RULES = [
    # Pod Security restricted refuses some of these on a pod before the
    # policy runs; on a Deployment only the policy refuses them.
    ("nfs", lambda s: s["volumes"].append({"name": "x", "nfs": {"server": "192.168.1.127", "path": "/srv/nfs"}}), "may use only emptyDir|violates PodSecurity"),
    ("ephemeral", lambda s: s["volumes"].append({"name": "x", "ephemeral": {"volumeClaimTemplate": {"spec": {"accessModes": ["ReadWriteOnce"], "resources": {"requests": {"storage": "1Gi"}}}}}}), "may use only emptyDir"),
    ("csi", lambda s: s["volumes"].append({"name": "x", "csi": {"driver": "nfs.csi.k8s.io"}}), "may use only emptyDir"),
    ("pvc", lambda s: s["volumes"].append({"name": "x", "persistentVolumeClaim": {"claimName": "data"}}), "may use only emptyDir"),
    ("hostpath", lambda s: s["volumes"].append({"name": "x", "hostPath": {"path": "/"}}), "may use only emptyDir|violates PodSecurity"),
    ("emptydir-unbounded", lambda s: [v["emptyDir"].pop("sizeLimit") for v in s["volumes"] if "emptyDir" in v], "every emptyDir sets a sizeLimit"),
    ("no-ephemeral-limit", lambda s: app_c(s)["resources"]["limits"].pop("ephemeral-storage"), "sets an ephemeral-storage limit"),
    ("runtimeclass", lambda s: s.update({"runtimeClassName": "nvidia"}), "may not set runtimeClassName"),
    ("nodename", lambda s: s.update({"nodeName": "k8s-master"}), "may not set nodeName"),
    ("nodeselector", lambda s: s.update({"nodeSelector": {"kubernetes.io/hostname": "k8s-node1"}}), "may not set nodeSelector"),
    ("affinity", lambda s: s.update({"affinity": {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [{"matchExpressions": [{"key": "kubernetes.io/hostname", "operator": "In", "values": ["k8s-node1"]}]}]}}}}), "may not set affinity"),
    ("toleration", lambda s: s.update({"tolerations": [{"key": "node-role.kubernetes.io/control-plane", "operator": "Exists", "effect": "NoSchedule"}]}), "default not-ready and unreachable tolerations"),
    ("hostnetwork", lambda s: s.update({"hostNetwork": True}), "host network|violates PodSecurity"),
    ("priority", lambda s: s.update({"priorityClassName": "critical"}), "only priority class guest"),
    # A GPU limit alone: the GPU Grant's shape (runtime class, node
    # selector, one container, its memory) is missing.
    ("gpu", lambda s: s["containers"][0].setdefault("resources", {}).setdefault("limits", {}).update({"nvidia.com/gpu": "1"}), GPU_SHAPE),
    ("serviceaccount", lambda s: s.update({"serviceAccountName": "cloud-secrets"}), "runs as service account default"),
    ("init", init_container, "the init container is named migrate"),
    ("init-second", lambda s: s["initContainers"].append(dict(migrate_container(s), name="migrate-2")), "at most one init container"),
    ("init-other-image", lambda s: init_of(s).update({"image": "docker.io/library/busybox:1.37"}), "the init container is named migrate"),
    ("init-sidecar", lambda s: init_of(s).update({"restartPolicy": "Always"}), "sets no restartPolicy"),
    ("init-gpu", lambda s: init_of(s).setdefault("resources", {}).setdefault("limits", {}).update({"nvidia.com/gpu": "1"}), "no GPU or other extended resource"),
    ("init-no-ephemeral-limit", lambda s: init_of(s)["resources"]["limits"].pop("ephemeral-storage"), "sets an ephemeral-storage limit"),
    ("share-pid", lambda s: s.update({"shareProcessNamespace": True}), "may not share its process namespace"),
    ("probe-host", probe_host, "may not name a host|violates PodSecurity"),
    ("readiness-host", probe_host_on("readinessProbe"), "may not name a host|violates PodSecurity"),
    ("startup-host", probe_host_on("startupProbe"), "may not name a host|violates PodSecurity"),
    # GPU Grants (I8): each part of the shape, and the tolerations it opens
    # only with it. A GPU pod gets no other priority class than guest.
    ("gpu-no-runtimeclass", gpu_and(lambda s: s.pop("runtimeClassName")), GPU_SHAPE),
    ("gpu-other-nodeselector", gpu_and(lambda s: s.update({"nodeSelector": {"kubernetes.io/hostname": "k8s-node1"}})), GPU_SHAPE),
    ("gpu-two", gpu("2"), GPU_SHAPE),
    ("gpu-memory-over", gpu(mem="8192"), GPU_SHAPE),
    ("gpu-no-memory", gpu_and(lambda s: app_c(s)["resources"]["limits"].pop("viktorbarzin.me/gpumem")), GPU_SHAPE),
    ("gpu-other-toleration", gpu_and(lambda s: s["tolerations"].append({"key": "node-role.kubernetes.io/control-plane", "operator": "Exists", "effect": "NoSchedule"})), "default not-ready and unreachable tolerations"),
    ("gpu-priority-core", gpu_and(lambda s: s.update({"priorityClassName": "critical"})), "only priority class guest"),
    ("gpu-toleration-alone", lambda s: s.update({"tolerations": copy.deepcopy(GPU_POD["tolerations"])}), "default not-ready and unreachable tolerations"),
    ("gpu-priority-gpu-class", gpu_and(lambda s: s.update({"priorityClassName": "nice-to-have-gpu"})), "only priority class guest"),
    # nfs Grants (I6): only a claim nfs-<name>.
    ("pvc-not-nfs", lambda s: s["volumes"].append({"name": "x", "persistentVolumeClaim": {"claimName": "nfsx"}}), "may use only emptyDir"),
    # BD4: a projected token for the API server or Vault only.
    ("token-audience", lambda s: s["volumes"].append({"name": "tok", "projected": {"sources": [{"serviceAccountToken": {"audience": "https://evil.example.com", "path": "token"}}]}}),
     "a projected service account token has the API server's audience or vault"),
    # I8: root and added capabilities only with Pod Security baseline.
    ("root", lambda s: app_c(s).setdefault("securityContext", {}).update({"runAsUser": 0, "runAsNonRoot": False}), "runs as root or adds a capability|violates PodSecurity"),
    ("cap-chown", lambda s: app_c(s).setdefault("securityContext", {}).setdefault("capabilities", {}).update({"add": ["CHOWN"]}), "runs as root or adds a capability|violates PodSecurity"),
]
for name, change, expect in POD_RULES:
    case(f"deploy-{name}", "kr", expect, f"App Deployment with {name}", variant(app, lambda o, ch=change: ch(spec_of(o))))



pod = as_pod(app, "rendered-app-pod")
# The App pod without its migrations, as Cloud renders an App with no
# migrate or before its first Deploy.
case("deploy-no-init", "kr", "ok", "App Deployment without an init container",
     variant(app, lambda o: spec_of(o).pop("initContainers")))
# The App pod without a healthCheckPath: the TCP readiness probe alone.
def tcp_probe(o):
    c = app_c(spec_of(o))
    port = c["readinessProbe"]["httpGet"]["port"]
    c["readinessProbe"] = {"tcpSocket": {"port": port}, "initialDelaySeconds": 2, "periodSeconds": 10}
    c.pop("livenessProbe")
    c.pop("startupProbe")


case("deploy-tcp-probe", "kr", "ok", "App Deployment with the TCP readiness probe and no liveness or startup probe",
     variant(app, tcp_probe))
case("pod-http-probes", "ka", "ok", "a pod from the rendered App template keeps its httpGet readiness, liveness and startup probes with no host",
     variant(pod, lambda o: None))
case("pod", "ka", "ok", "a pod from the rendered App template (Pod Security restricted and cloud-managed-pod)", pod)
case("pod-edge", "ka", "ok", "a pod from the rendered edge template", as_pod(edge, "rendered-edge-pod"))
case("pod-proxy", "ka", "ok", "a pod from the rendered oauth2-proxy template", as_pod(proxy, "rendered-proxy-pod"))
for name, change, expect in POD_RULES:
    case(f"pod-{name}", "ka", expect, f"pod with {name}", variant(pod, lambda o, ch=change: ch(spec_of(o))))
# Kyverno gives a Cloud GPU pod priority class guest before validation;
# the refusal must still name the GPU.
case("pod-gpu-kyverno", "ka", GPU_SHAPE, "GPU pod after Kyverno set priority class guest",
     variant(pod, lambda o: (o["spec"]["containers"][0].setdefault("resources", {}).setdefault("limits", {}).update({"nvidia.com/gpu": "1"}),
                             o["spec"].update({"priorityClassName": "guest"}))))

# --- Grants on App code pods (the cloud repo's spec 001-grants) --------------------
SVC_NAME = meta_of(app)["labels"][SERVICE]


def grant_sa(s):
    s.update({"serviceAccountName": "grant-" + SVC_NAME, "automountServiceAccountToken": False})
    s["volumes"].append({"name": "grant-token", "projected": {"sources": [{"serviceAccountToken": {"audience": "vault", "expirationSeconds": 600, "path": "token"}}]}})


def nfs_claim(s):
    s["volumes"].append({"name": "nfs-photos", "persistentVolumeClaim": {"claimName": "nfs-photos"}})
    app_c(s).setdefault("volumeMounts", []).append({"name": "nfs-photos", "mountPath": "/mnt/photos"})


GRANT_OK = [
    ("gpu", gpu(), "a GPU Grant: runtime class nvidia, the GPU node selector and toleration, guest, one GPU and 850 MiB of GPU memory"),
    ("gpu-max-memory", gpu(mem="4096"), "a GPU Grant with 4096 MiB of GPU memory, the most"),
    ("grant-sa", grant_sa, "service account grant-<its Service>, no automounted token and a projected token for Vault"),
    ("nfs-claim", nfs_claim, "an nfs Grant's claim nfs-photos mounted at /mnt/photos"),
]
for name, change, what in GRANT_OK:
    case(f"deploy-{name}", "kr", "ok", f"App Deployment with {what}", variant(app, lambda o, ch=change: ch(spec_of(o))))
    case(f"pod-{name}", "ka", "ok", f"App pod with {what}", variant(pod, lambda o, ch=change: ch(spec_of(o))))
SA_DEFAULT = "runs as service account default"
case("deploy-grant-sa-other-service", "kr", SA_DEFAULT, "App Deployment as another Service's grant-* account",
     variant(app, lambda o: (grant_sa(spec_of(o)), spec_of(o).update({"serviceAccountName": "grant-other"}))))
case("deploy-grant-sa-automount", "kr", "sets automountServiceAccountToken false", "App Deployment as grant-<its Service> with the token automounted",
     variant(app, lambda o: (grant_sa(spec_of(o)), spec_of(o).pop("automountServiceAccountToken"))))
case("edge-grant-sa", "kr", SA_DEFAULT, "edge Deployment as grant-<its App>",
     variant(edge, lambda o: spec_of(o).update({"serviceAccountName": "grant-" + SVC_NAME, "automountServiceAccountToken": False})))
case("edge-gpu", "kr", "no GPU or other extended resource|the edge runs as Cloud renders it", "edge Deployment with a GPU",
     variant(edge, lambda o: (spec_of(o)["containers"][0]["resources"]["limits"].update({"nvidia.com/gpu": "1", "viktorbarzin.me/gpumem": "850"}), spec_of(o).update(copy.deepcopy(GPU_POD)))))
case("edge-nfs-claim", "kr", "may use only emptyDir|the edge mounts only", "edge Deployment with an nfs Grant's claim",
     variant(edge, lambda o: spec_of(o).setdefault("volumes", []).append({"name": "nfs-photos", "persistentVolumeClaim": {"claimName": "nfs-photos"}})))

# Root and capabilities (I8) in a namespace with Pod Security baseline.
BASELINE_NS = os.environ.get("BASELINE_NS", "p-base")


def in_baseline(o):
    o["metadata"]["namespace"] = BASELINE_NS
    follow_images(o, target, BASELINE_NS)


def root_app(s):
    app_c(s).setdefault("securityContext", {}).update({"runAsUser": 0, "runAsNonRoot": False, "capabilities": {"drop": ["ALL"], "add": ["CHOWN", "SETUID", "SETGID"]}})


ROOT_MSG = "runs as root or adds a capability"
case("pod-root-baseline", "ka", "ok", f"App pod as root with CHOWN, SETUID and SETGID in {BASELINE_NS} (Pod Security baseline)",
     variant(pod, lambda o: (root_app(spec_of(o)), in_baseline(o))))
case("pod-root-restricted", "ka", ROOT_MSG + "|violates PodSecurity", "the same root App pod in a restricted namespace",
     variant(pod, lambda o: root_app(spec_of(o))))
case("pod-cap-sysadmin-baseline", "ka", ROOT_MSG + "|violates PodSecurity", f"App pod adding SYS_ADMIN in {BASELINE_NS}",
     variant(pod, lambda o: (app_c(spec_of(o)).setdefault("securityContext", {}).setdefault("capabilities", {}).update({"add": ["SYS_ADMIN"]}), in_baseline(o))))
case("pod-edge-root-baseline", "ka", ROOT_MSG + "|the edge runs as Cloud renders it", f"edge pod as root in {BASELINE_NS}",
     variant(as_pod(edge, "rendered-edge-root"), lambda o: (spec_of(o)["containers"][0].setdefault("securityContext", {}).update({"runAsUser": 0, "runAsNonRoot": False}), in_baseline(o))))

# The tailnet container (I20, BD24): infra's pin, no added capability.
TAILNET_IMAGE = os.environ.get("TAILNET_IMAGE")
if TAILNET_IMAGE:
    def tailnet(image=TAILNET_IMAGE, caps=None):
        def f(s):
            c = app_c(s)
            t = {"name": "tailnet", "image": image, "securityContext": copy.deepcopy(c.get("securityContext", {})),
                 "resources": copy.deepcopy(c.get("resources", {}))}
            if caps:
                t["securityContext"].setdefault("capabilities", {}).update({"add": caps})
            s["containers"].append(t)
        return f
    TAILNET_MSG = "a container named tailnet runs"
    case("deploy-tailnet", "kr", "ok", "App Deployment with the pinned tailnet container", variant(app, lambda o: tailnet()(spec_of(o))))
    case("pod-tailnet", "ka", "ok", "App pod with the pinned tailnet container", variant(pod, lambda o: tailnet()(spec_of(o))))
    case("deploy-tailnet-other-image", "kr", TAILNET_MSG, "App Deployment with a tailnet container of another image",
         variant(app, lambda o: tailnet("docker.io/tailscale/tailscale:latest")(spec_of(o))))
    case("deploy-tailnet-net-admin", "kr", TAILNET_MSG + "|" + ROOT_MSG, "App Deployment with a tailnet container adding NET_ADMIN",
         variant(app, lambda o: tailnet(caps=["NET_ADMIN"])(spec_of(o))))
PROM = "prometheus.io/\\* annotations"
case("deploy-prometheus", "kr", PROM, "App Deployment whose pods ask to be scraped",
     variant(app, lambda o: meta_of(o).setdefault("annotations", {}).update({"prometheus.io/scrape": "true", "prometheus.io/port": "3000"})))
case("pod-prometheus", "ka", PROM, "pod asking to be scraped",
     variant(pod, lambda o: meta_of(o).setdefault("annotations", {}).update({"prometheus.io/scrape": "true"})))

# --- the edge Deployment ------------------------------------------------------------
E_ONE = "an edge pod has one container, edge"
E_RUNS = "the edge runs as Cloud renders it"
E_PORT = "the edge has one port, edge = 8080"
E_PROBE = "the edge has a tcpSocket readiness probe"
E_MOUNTS = "the edge mounts only ConfigMap edge-"


def ec(s):
    return s["containers"][0]


# A built App image. Before its first Deploy an App runs the edge's own
# pinned Caddy (the "Not deployed yet" page), so the rendered App image
# would equal the edge pin and prove nothing.
BUILT_APP_IMAGE = "ghcr.io/viktorbarzin/cloud-recipes_recipes@sha256:" + "a" * 64


def mount(s, path):
    return [m for m in ec(s)["volumeMounts"] if m["mountPath"] == path][0]


def edge_secret(s):
    return [e for e in ec(s)["env"] if e["name"] == "CLOUD_EDGE_SECRET"][0]


EDGE_RULES = [
    ("image", lambda s: ec(s).update({"image": "docker.io/library/caddy:latest"}), E_ONE),
    ("renamed", lambda s: ec(s).update({"name": "caddy"}), E_ONE),
    ("app-image", lambda s: ec(s).update({"image": BUILT_APP_IMAGE}), E_ONE),
    ("second-container", lambda s: s["containers"].append(app_container_alone()), E_ONE),
    ("command", lambda s: ec(s).update({"command": ["/bin/sh", "-c", "caddy reverse-proxy --from :8080 --to app-x:80"]}), E_RUNS),
    ("args", lambda s: ec(s).update({"args": ["caddy", "run", "--config", "/run/caddy/Caddyfile", "--adapter", "caddyfile"]}), E_RUNS),
    ("env", lambda s: ec(s)["env"].append({"name": "CADDY_ADMIN", "value": "0.0.0.0:2019"}), E_RUNS),
    ("env-from", lambda s: ec(s)["env"][0].update({"valueFrom": {"configMapKeyRef": {"name": "x", "key": "y"}}, "value": None}) or ec(s)["env"][0].pop("value"), E_RUNS),
    ("envfrom", lambda s: ec(s).update({"envFrom": [{"configMapRef": {"name": "x"}}]}), E_RUNS),
    ("poststart", lambda s: ec(s).update({"lifecycle": {"postStart": {"exec": {"command": ["/bin/sh", "-c", "true"]}}}}), E_RUNS),
    ("liveness", lambda s: ec(s).update({"livenessProbe": {"exec": {"command": ["/bin/sh", "-c", "true"]}}}), E_RUNS),
    ("port-9090", lambda s: ec(s)["ports"][0].update({"containerPort": 9090}), E_PORT),
    ("port-renamed", lambda s: ec(s)["ports"][0].update({"name": "web"}), E_PORT),
    ("second-port", lambda s: ec(s)["ports"].append({"name": "admin", "containerPort": 2019}), E_PORT),
    ("no-probe", lambda s: ec(s).pop("readinessProbe"), E_PROBE),
    ("exec-probe", lambda s: ec(s).update({"readinessProbe": {"exec": {"command": ["/bin/true"]}, "periodSeconds": 5}}), E_PROBE),
    ("probe-other-port", lambda s: ec(s)["readinessProbe"]["tcpSocket"].update({"port": 9090}), E_PROBE),
    ("config-emptydir", lambda s: (s["volumes"].append({"name": "shared", "emptyDir": {"sizeLimit": "1Mi"}}), mount(s, "/etc/caddy").update({"name": "shared"})), E_MOUNTS),
    ("config-other-cm", lambda s: [v["configMap"].update({"name": "edge-other"}) for v in s["volumes"] if "configMap" in v], E_MOUNTS),
    ("config-emails-cm", lambda s: [v["configMap"].update({"name": "auth-recipes"}) for v in s["volumes"] if "configMap" in v], E_MOUNTS),
    ("config-items", lambda s: [v["configMap"].update({"items": [{"key": "Caddyfile", "path": "Caddyfile"}]}) for v in s["volumes"] if "configMap" in v], E_MOUNTS),
    ("config-subpath", lambda s: mount(s, "/etc/caddy").update({"subPath": "Caddyfile"}), E_MOUNTS),
    ("config-writable", lambda s: mount(s, "/etc/caddy").update({"readOnly": False}), E_MOUNTS),
    ("extra-mount", lambda s: (s["volumes"].append({"name": "tmp", "emptyDir": {"sizeLimit": "1Mi"}}), ec(s)["volumeMounts"].append({"name": "tmp", "mountPath": "/tmp"})), E_MOUNTS),
    # The edge secret: only CLOUD_EDGE_SECRET, only from the App's own Secret
    # edge-<app> key secret, never optional.
    ("secret-other-secret", lambda s: edge_secret(s)["valueFrom"]["secretKeyRef"].update({"name": "env-menu"}), E_RUNS),
    ("secret-other-key", lambda s: edge_secret(s)["valueFrom"]["secretKeyRef"].update({"key": "url"}), E_RUNS),
    ("secret-optional", lambda s: edge_secret(s)["valueFrom"]["secretKeyRef"].update({"optional": True}), E_RUNS),
    ("secret-literal", lambda s: (edge_secret(s).pop("valueFrom"), edge_secret(s).update({"value": "known"})), E_RUNS),
    ("secret-from-cm", lambda s: edge_secret(s).update({"valueFrom": {"configMapKeyRef": {"name": "edge-menu", "key": "Caddyfile"}}}), E_RUNS),
    ("secret-renamed", lambda s: edge_secret(s).update({"name": "CADDY_ADMIN"}), E_RUNS),
    ("env-second-secret", lambda s: ec(s)["env"].append(dict(copy.deepcopy(edge_secret(s)), name="OTHER")), E_RUNS),
    ("env-twice", lambda s: [e.update({"name": "XDG_CONFIG_HOME", "value": "/run/caddy/config"}) for e in ec(s)["env"] if e["name"] == "XDG_DATA_HOME"], E_RUNS),
    ("init", lambda s: s.update({"initContainers": [migrate_container(s)]}), "only an App pod may have an init container"),
]
for name, change, expect in EDGE_RULES:
    case(f"edge-{name}", "kr", expect, f"edge Deployment with {name}", variant(edge, lambda o, ch=change: ch(spec_of(o))))
case("edge-pod-port-9090", "ka", E_PORT, "edge pod with port edge = 9090", variant(as_pod(edge, "edge-9090"), lambda o: ec(spec_of(o))["ports"][0].update({"containerPort": 9090})))
case("app-as-edge", "kr", "only an App pod may have an init container|" + E_ONE, "App Deployment labelled component=edge", variant(app, relabel("edge")))
# Replicas (the cloud repo's B06): a suspended App runs 0 replicas, and only
# an App may; its edge and oauth2-proxy always run, so its address answers.
E_REPLICAS = "only an App or a worker Deployment may run 0 replicas"
case("app-zero-replicas", "kr", "ok", "App Deployment with 0 replicas (a suspended App)",
     variant(app, lambda o: o["spec"].update({"replicas": 0})))
case("edge-zero-replicas", "kr", E_REPLICAS, "edge Deployment with 0 replicas",
     variant(edge, lambda o: o["spec"].update({"replicas": 0})))
case("auth-zero-replicas", "kr", E_REPLICAS, "oauth2-proxy Deployment with 0 replicas",
     variant(proxy, lambda o: o["spec"].update({"replicas": 0})))
# Instances (the cloud repo's B21): an App runs 1 to 3, so no Deployment
# runs more than 3; the App's PodDisruptionBudget keeps one pod and no more.
E_MAX_REPLICAS = "runs at most 3 replicas"
assert app["spec"].get("replicas") == 2, "the public App runs 2 instances (tests/cloud-access/render.ts)"
case("app-three-replicas", "kr", "ok", "App Deployment with 3 replicas (3 instances)",
     variant(app, lambda o: o["spec"].update({"replicas": 3})))
case("app-four-replicas", "kr", E_MAX_REPLICAS, "App Deployment with 4 replicas",
     variant(app, lambda o: o["spec"].update({"replicas": 4})))
case("edge-four-replicas", "kr", E_MAX_REPLICAS, "edge Deployment with 4 replicas",
     variant(edge, lambda o: o["spec"].update({"replicas": 4})))
pdb = one("PodDisruptionBudget", "app-menu")
assert pdb["spec"].get("minAvailable") == 1 and pdb["spec"].get("unhealthyPodEvictionPolicy") == "AlwaysAllow", "the App's PDB keeps one pod and lets an unhealthy one go"
assert not of_kind("PodDisruptionBudget", **{SERVICE: "recipes"}), "an App with one instance has no PDB"
E_PDB_MIN = "sets minAvailable 1 and no maxUnavailable"
E_PDB_POLICY = "unhealthyPodEvictionPolicy AlwaysAllow"
E_PDB_SELECT = "selects the pods of one App by matchLabels only"
# App pods spread over nodes when they can: exactly one soft constraint.
E_SPREAD = "only an App pod may set topologySpreadConstraints"
spread = app["spec"]["template"]["spec"].get("topologySpreadConstraints")
assert spread and len(spread) == 1 and spread[0]["whenUnsatisfiable"] == "ScheduleAnyway", "the App's pods spread over nodes, softly"


def spread_edit(change):
    def f(o):
        change(o["spec"]["template"]["spec"]["topologySpreadConstraints"][0])
    return f


case("spread-hard", "kr", E_SPREAD, "App pods that must spread (DoNotSchedule)",
     variant(app, spread_edit(lambda c: c.update({"whenUnsatisfiable": "DoNotSchedule"}))))
case("spread-zone", "kr", E_SPREAD, "App pods spread over another topology key",
     variant(app, spread_edit(lambda c: c.update({"topologyKey": "topology.kubernetes.io/zone"}))))
case("spread-skew", "kr", E_SPREAD, "App pods spread with maxSkew 2",
     variant(app, spread_edit(lambda c: c.update({"maxSkew": 2}))))
case("spread-other-app", "kr", E_SPREAD, "App pods spread over another App's pods",
     variant(app, spread_edit(lambda c: c["labelSelector"]["matchLabels"].update({SERVICE: "recipes"}))))
case("spread-expressions", "kr", E_SPREAD, "App pods spread over pods matched by expressions",
     variant(app, spread_edit(lambda c: c["labelSelector"].update({"matchExpressions": [{"key": COMPONENT, "operator": "Exists"}]}))))
case("spread-two", "kr", E_SPREAD, "App pods with two spread constraints",
     variant(app, lambda o: o["spec"]["template"]["spec"]["topologySpreadConstraints"].append(dict(o["spec"]["template"]["spec"]["topologySpreadConstraints"][0], topologyKey="topology.kubernetes.io/zone"))))
case("spread-edge", "kr", E_SPREAD, "edge pods with a spread constraint",
     variant(edge, lambda o: o["spec"]["template"]["spec"].update({"topologySpreadConstraints": [{"maxSkew": 1, "topologyKey": "kubernetes.io/hostname", "whenUnsatisfiable": "ScheduleAnyway", "labelSelector": {"matchLabels": {COMPONENT: "edge", SERVICE: "menu"}}}]})))
case("pdb-min-two", "kr", E_PDB_MIN, "PodDisruptionBudget with minAvailable 2",
     variant(pdb, lambda o: o["spec"].update({"minAvailable": 2})))
case("pdb-min-percent", "kr", E_PDB_MIN, "PodDisruptionBudget with minAvailable 100%",
     variant(pdb, lambda o: o["spec"].update({"minAvailable": "100%"})))
case("pdb-max-unavailable", "kr", E_PDB_MIN, "PodDisruptionBudget with maxUnavailable 0 instead",
     variant(pdb, lambda o: (o["spec"].pop("minAvailable"), o["spec"].update({"maxUnavailable": 0}))))
case("pdb-if-healthy", "kr", E_PDB_POLICY, "PodDisruptionBudget with unhealthyPodEvictionPolicy IfHealthyBudget",
     variant(pdb, lambda o: o["spec"].update({"unhealthyPodEvictionPolicy": "IfHealthyBudget"})))
case("pdb-no-policy", "kr", E_PDB_POLICY, "PodDisruptionBudget without unhealthyPodEvictionPolicy",
     variant(pdb, lambda o: o["spec"].pop("unhealthyPodEvictionPolicy")))
case("pdb-edge", "kr", E_PDB_SELECT, "PodDisruptionBudget on edge pods",
     variant(pdb, lambda o: o["spec"]["selector"]["matchLabels"].update({COMPONENT: "edge"})))
# Without the service label the name rule refuses it first.
case("pdb-no-service", "kr", "is named app-<its App>", "PodDisruptionBudget on every App pod of the namespace",
     variant(pdb, lambda o: o["spec"]["selector"]["matchLabels"].pop(SERVICE)))
case("pdb-expressions", "kr", E_PDB_SELECT, "PodDisruptionBudget with matchExpressions",
     variant(pdb, lambda o: o["spec"]["selector"].update({"matchExpressions": [{"key": COMPONENT, "operator": "Exists"}]})))
case("pdb-other-name", "kr", "is named app-<its App>", "a second PodDisruptionBudget for the same App",
     variant(pdb, lambda o: o["metadata"].update({"name": "app-menu-more"})))
case("pdb-admin-edge", "ka", E_PDB_SELECT, "PodDisruptionBudget on edge pods, as admin",
     variant(pdb, lambda o: o["spec"]["selector"]["matchLabels"].update({COMPONENT: "edge"})))
# The App's preStop delay (B06): Cloud renders exec sleep 5 (the rendered
# App Deployment above); the native sleep action passes too, for when the
# provider renders it. The edge may have no hook at all (edge-poststart).
assert app_c(spec_of(app)).get("lifecycle", {}).get("preStop", {}).get("exec", {}).get("command") == ["sleep", "5"], "the App's preStop sleep"
case("app-prestop-sleep-action", "kr", "ok", "App Deployment with a preStop sleep action of 5 s",
     variant(app, lambda o: app_c(spec_of(o)).update({"lifecycle": {"preStop": {"sleep": {"seconds": 5}}}})))
case("edge-prestop-sleep", "kr", E_RUNS, "edge Deployment with a preStop sleep action",
     variant(edge, lambda o: ec(spec_of(o)).update({"lifecycle": {"preStop": {"sleep": {"seconds": 5}}}})))
# The drain handoff (Cloud backlog B10, scripts/cloud-drain-handoff.sh): a
# rollout restart adds only kubectl.kubernetes.io/restartedAt to the pod
# template, and the App, edge and oauth2-proxy are each admitted with it.
# Admin stands in for the kured-sentinel-gate and k8s-upgrade accounts.
def restarted(o):
    t = o["spec"]["template"]["metadata"]
    t["annotations"] = dict(t.get("annotations") or {}, **{"kubectl.kubernetes.io/restartedAt": "2026-11-16T02:00:00Z"})


for name, obj in [("app", app), ("edge", edge), ("auth", proxy)]:
    case(f"{name}-drain-restart", "ka", "ok", f"{name} Deployment after a drain handoff's rollout restart", variant(obj, restarted))
# Authentik's public host at its sign-in address (spec 002-app-sign-in):
# App, oauth2-proxy, migrate and job pods carry exactly one hostAliases
# entry, authentik.<base> at the terminator's cluster IP; nothing else
# carries one (workers, crons, edges and toolboxes reach no sign-in).
H_ALIAS = "a pod carries no hostAliases"
HOST_ALIASES = spec_of(app).get("hostAliases")
if HOST_ALIASES:
    SIGN_IN = json.loads(os.environ["SIGN_IN"])
    ALIAS = {"ip": SIGN_IN["address"], "hostnames": [SIGN_IN["host"]]}
    assert HOST_ALIASES == [ALIAS], f"the App pod's hostAliases {HOST_ALIASES} is infra's {ALIAS}"

    def aliases(entries):
        return lambda o: spec_of(o).update({"hostAliases": entries})

    case("alias-app-none", "kr", "ok", "App Deployment with no hostAliases (an App before spec 002-app-sign-in)",
         variant(app, lambda o: spec_of(o).pop("hostAliases")))
    ALIAS_REFUSED = [
        ("second", [ALIAS, {"ip": "10.0.20.200", "hostnames": ["vault.viktorbarzin.me"]}], "a second entry"),
        ("twice", [ALIAS, ALIAS], "the entry twice"),
        ("other-ip", [dict(ALIAS, ip="10.0.20.200")], "Authentik's host at another address"),
        ("public-ip", [dict(ALIAS, ip="176.12.22.76")], "Authentik's host at the home WAN address"),
        ("other-host", [dict(ALIAS, hostnames=["vault.viktorbarzin.me"])], "another host at the sign-in address"),
        ("two-hosts", [dict(ALIAS, hostnames=[SIGN_IN["host"], "vault.viktorbarzin.me"])], "a second host in the entry"),
    ]
    for name, entries, what in ALIAS_REFUSED:
        case(f"alias-app-{name}", "kr", H_ALIAS, f"App Deployment with {what}", variant(app, aliases(entries)))
    case("alias-proxy-other-ip", "kr", H_ALIAS, "oauth2-proxy Deployment with Authentik's host at another address",
         variant(proxy, aliases([dict(ALIAS, ip="10.0.20.200")])))
    case("alias-edge", "kr", H_ALIAS, "edge Deployment with the sign-in entry", variant(edge, aliases([ALIAS])))
    case("alias-pod-edge", "ka", H_ALIAS, "edge pod with the sign-in entry", variant(as_pod(edge, "edge-alias"), aliases([ALIAS])))

# The edge from before app-kit K1, without the edge secret (two env values),
# is refused.
case("edge-v1-env", "kr", E_RUNS, "edge Deployment without CLOUD_EDGE_SECRET, as before app-kit K1",
     variant(edge, lambda o: ec(spec_of(o))["env"].remove(edge_secret(spec_of(o)))))

# --- the oauth2-proxy Deployment -----------------------------------------------------
A_ONE = "an oauth2-proxy pod has one container, oauth2-proxy"
A_RUNS = "the oauth2-proxy runs as Cloud renders it"
A_PORT = "the oauth2-proxy has one port, http = 4180"
A_MOUNTS = "the oauth2-proxy mounts only ConfigMap auth-"


def arg(prefix, value):
    def f(s):
        args = ec(s)["args"]
        i = [n for n, a in enumerate(args) if a.startswith(prefix + "=")]
        assert len(i) == 1, f"no single {prefix} in {args}"
        args[i[0]] = f"{prefix}={value}"
    return f


# App sign-in (the cloud repo's spec 002-app-sign-in): Cloud renders each
# oauth2-proxy on its App's own client. Infra admits the shape on the shared
# client cloud-apps beside it until the contract step, so that shape is built
# here from infra's own pin, as Cloud rendered it before: the args with the
# App's host, and a private App's emails file mounted from ConfigMap
# auth-<app>. The cases below that change one thing run on it; the App's own
# client has its own cases after them.
APP_CLIENT_ID = "--client-id=cloud-app-"
PROXY_HOST = next(a for a in ec(spec_of(proxy))["args"] if a.startswith("--whitelist-domain=")).split("=", 1)[1]
PUBLIC_PROXY_HOST = next(a for a in ec(spec_of(public_proxy))["args"] if a.startswith("--whitelist-domain=")).split("=", 1)[1]
app_client = any(a.startswith(APP_CLIENT_ID) for a in ec(spec_of(proxy))["args"])
if app_client:
    SHARED = json.loads(os.environ["OAUTH2_PROXY_SHARED"])

    def shared_proxy(o, args, host, emails):
        o = copy.deepcopy(o)
        s = spec_of(o)
        ec(s)["args"] = [a.replace("@APP@.viktorbarzin.me", host) for a in args]
        s.pop("hostAliases", None)
        if emails:
            s["volumes"] = [{"name": "emails", "configMap": {"name": o["metadata"]["name"]}}]
            ec(s)["volumeMounts"] = [{"name": "emails", "mountPath": SHARED["emails_dir"], "readOnly": True}]
        return o

    app_proxy, app_public_proxy = proxy, public_proxy
    proxy = shared_proxy(app_proxy, SHARED["args_private"], PROXY_HOST, True)
    public_proxy = shared_proxy(app_public_proxy, SHARED["args_public"], PUBLIC_PROXY_HOST, False)
    case("proxy-shared", "kr", "ok", "private App's oauth2-proxy on the shared client, as before spec 002-app-sign-in", proxy)
    case("public-proxy-shared", "kr", "ok", "public App's oauth2-proxy on the shared client, as before spec 002-app-sign-in", public_proxy)
    case("pod-proxy-shared", "ka", "ok", "a pod from the private oauth2-proxy on the shared client", as_pod(proxy, "shared-proxy-pod"))

PROXY_RULES = [
    ("image", lambda s: ec(s).update({"image": "quay.io/oauth2-proxy/oauth2-proxy:latest"}), A_ONE),
    ("app-image", lambda s: ec(s).update({"image": BUILT_APP_IMAGE}), A_ONE),
    ("second-container", lambda s: s["containers"].append(app_container_alone()), A_ONE),
    ("command", lambda s: ec(s).update({"command": ["/bin/oauth2-proxy"]}), A_RUNS),
    ("upstream-app", arg("--upstream", f"http://app-recipes.{target}.svc.cluster.local:80/"), A_RUNS),
    ("upstream-other-ns", arg("--upstream", "http://edge-recipes.p-other.svc.cluster.local:80/"), A_RUNS),
    ("upstream-vault", arg("--upstream", "http://vault-active.vault.svc.cluster.local:8200/"), A_RUNS),
    ("client-id", arg("--client-id", "kubernetes"), A_RUNS),
    ("cookie-domain-parent", lambda s: ec(s)["args"].append("--cookie-domain=.viktorbarzin.me"), A_RUNS),
    ("cookie-name-plain", arg("--cookie-name", "_oauth2_proxy"), A_RUNS),
    ("other-host", arg("--redirect-url", "https://menu.viktorbarzin.me/oauth2/callback"), A_RUNS),
    ("issuer", arg("--oidc-issuer-url", "https://evil.example.com/"), A_RUNS),
    ("skip-jwt", lambda s: ec(s)["args"].append("--skip-jwt-bearer-tokens=true"), A_RUNS),
    ("email-domain", lambda s: ec(s)["args"].append("--email-domain=*"), A_RUNS),
    ("env", lambda s: ec(s).update({"env": [{"name": "OAUTH2_PROXY_EMAIL_DOMAINS", "value": "*"}]}), A_RUNS),
    ("envfrom-other", lambda s: ec(s)["envFrom"][0]["secretRef"].update({"name": "env-recipes"}), A_RUNS),
    ("envfrom-cm", lambda s: ec(s)["envFrom"].append({"configMapRef": {"name": "auth-recipes"}}), A_RUNS),
    ("exec-probe", lambda s: ec(s).update({"livenessProbe": {"exec": {"command": ["/bin/true"]}}}), A_RUNS),
    ("port", lambda s: ec(s)["ports"][0].update({"containerPort": 8080}), A_PORT),
    ("second-port", lambda s: ec(s)["ports"].append({"name": "metrics", "containerPort": 44180}), A_PORT),
    ("emails-other-cm", lambda s: [v["configMap"].update({"name": "auth-menu"}) for v in s["volumes"] if "configMap" in v], A_MOUNTS),
    ("emails-writable", lambda s: ec(s)["volumeMounts"][0].update({"readOnly": False}), A_MOUNTS),
]
for name, change, expect in PROXY_RULES:
    case(f"proxy-{name}", "kr", expect, f"oauth2-proxy Deployment with {name}", variant(proxy, lambda o, ch=change: ch(spec_of(o))))


# The shape a custom-domain Grant renders (the cloud repo's spec 001-grants,
# D35): a relative --redirect-url and one --whitelist-domain per host. The
# shape before it (one absolute redirect on its App's host) stays admitted.
def relative_redirect(s):
    arg("--redirect-url", "/oauth2/callback")(s)


case("proxy-relative-redirect", "kr", "ok", "oauth2-proxy Deployment with --redirect-url=/oauth2/callback",
     variant(proxy, lambda o: relative_redirect(spec_of(o))))
NEW_PROXY_RULES = [
    ("whitelist-other", lambda s: ec(s)["args"].append("--whitelist-domain=evil.example.com"), A_RUNS),
    ("whitelist-parent", lambda s: ec(s)["args"].append("--whitelist-domain=.viktorbarzin.me"), A_RUNS),
    ("whitelist-none", lambda s: [ec(s)["args"].remove(a) for a in [a for a in ec(s)["args"] if a.startswith("--whitelist-domain=")]], A_RUNS),
    ("redirect-none", lambda s: [ec(s)["args"].remove(a) for a in [a for a in ec(s)["args"] if a.startswith("--redirect-url=")]], A_RUNS),
    ("redirect-twice", lambda s: ec(s)["args"].append("--redirect-url=https://%s/oauth2/callback" % PROXY_HOST), A_RUNS),
    ("redirect-other-path", arg("--redirect-url", "/elsewhere"), A_RUNS),
    ("fixed-twice", lambda s: ec(s)["args"].append(next(a for a in ec(s)["args"] if a.startswith("--client-id="))), A_RUNS),
]
for name, change, expect in NEW_PROXY_RULES:
    case(f"proxy-relative-{name}", "kr", expect, f"oauth2-proxy Deployment with a relative redirect and {name}",
         variant(proxy, lambda o, ch=change: (relative_redirect(spec_of(o)), ch(spec_of(o)))))
case("app-as-proxy", "kr", "only an App pod may have an init container|" + A_ONE, "App Deployment labelled component=oauth2-proxy (Calico lets those reach Authentik)", variant(app, relabel("oauth2-proxy")))


def drop_arg(value):
    def f(s):
        ec(s)["args"].remove(value)
    return f


EMAILS_FILE = "--authenticated-emails-file=/etc/oauth2-proxy/emails"
ANY_EMAIL = "--email-domain=*"
assert ANY_EMAIL in ec(spec_of(public_proxy))["args"] and EMAILS_FILE not in ec(spec_of(public_proxy))["args"], "a public App's oauth2-proxy has --email-domain=* and no emails file"
assert "volumeMounts" not in ec(spec_of(public_proxy)) and not spec_of(public_proxy).get("volumes"), "a public App's oauth2-proxy mounts nothing"
PUBLIC_PROXY_RULES = [
    ("emails-file-too", lambda s: ec(s)["args"].insert(ec(s)["args"].index(ANY_EMAIL), EMAILS_FILE), A_RUNS),
    ("no-gate", drop_arg(ANY_EMAIL), A_RUNS),
    ("emails-mount", lambda s: (s.update({"volumes": [{"name": "emails", "configMap": {"name": "auth-menu"}}]}),
                                ec(s).update({"volumeMounts": [{"name": "emails", "mountPath": "/etc/oauth2-proxy", "readOnly": True}]})), A_MOUNTS),
    ("emptydir", lambda s: (s.update({"volumes": [{"name": "x", "emptyDir": {"sizeLimit": "1Mi"}}]}),
                            ec(s).update({"volumeMounts": [{"name": "x", "mountPath": "/tmp"}]})), A_MOUNTS),
    # The private args with no allowlist mounted: every account gets in.
    ("emails-file-unmounted", lambda s: ec(s)["args"].__setitem__(ec(s)["args"].index(ANY_EMAIL), EMAILS_FILE), A_MOUNTS),
    ("upstream-edge", arg("--upstream", "http://edge-menu.%s.svc.cluster.local:80/" % target), A_RUNS),
]
for name, change, expect in PUBLIC_PROXY_RULES:
    case(f"public-proxy-{name}", "kr", expect, f"public App's oauth2-proxy Deployment with {name}", variant(public_proxy, lambda o, ch=change: ch(spec_of(o))))
case("proxy-email-domain-with-file", "kr", A_RUNS, "private App's oauth2-proxy with --email-domain=* beside its emails file",
     variant(proxy, lambda o: ec(spec_of(o))["args"].insert(ec(spec_of(o))["args"].index(EMAILS_FILE) + 1, ANY_EMAIL)))


def v1_proxy_args(o):
    """The private oauth2-proxy before app-kit K1: upstream its edge, 1h cookie
    named _oauth2_proxy with --cookie-domain, no X-Auth-Request headers."""
    args = ec(spec_of(o))["args"]
    host = next(a for a in args if a.startswith("--whitelist-domain=")).split("=", 1)[1]
    old = {
        "--upstream=static://202": [f"--upstream=http://edge-recipes.{target}.svc.cluster.local:80/"],
        "--cookie-expire=12h": ["--cookie-expire=1h"],
        "--cookie-name=__Host-oauth2_proxy": ["--cookie-name=_oauth2_proxy", f"--cookie-domain={host}"],
        "--set-xauthrequest=true": [],
    }
    args[:] = [b for a in args for b in old.get(a, [a])]


case("proxy-v1", "kr", A_RUNS, "private App's oauth2-proxy as before app-kit K1, proxying to its edge", variant(proxy, v1_proxy_args))

# --- the oauth2-proxy on its App's own client (spec 002-app-sign-in) ----------------
# Rendered by Cloud (app_proxy, app_public_proxy, admitted above as
# rendered): --client-id=cloud-app-<its App>-<6 hex>, the same slug in the
# issuer and JWKS URLs on Authentik's public host, --client-secret=public,
# PKCE, offline_access, --cookie-refresh=15m, --skip-jwt-bearer-tokens,
# --email-domain=* and the groups as the gate.
if app_client:
    a_args = ec(spec_of(app_proxy))["args"]
    CID = next(a for a in a_args if a.startswith(APP_CLIENT_ID))
    SLUG = CID.split("=", 1)[1]
    HEX = SLUG.rsplit("-", 1)[1]
    ISSUER = next(a for a in a_args if a.startswith("--oidc-issuer-url="))
    JWKS = next(a for a in a_args if a.startswith("--oidc-jwks-url="))
    GROUP = "--allowed-group="
    assert SLUG == f"cloud-app-recipes-{HEX}" and ISSUER.endswith(f"/application/o/{SLUG}/") and JWKS.endswith(f"/application/o/{SLUG}/jwks/"), "the private App's own client"
    assert ANY_EMAIL in a_args and EMAILS_FILE not in a_args and not spec_of(app_proxy).get("volumes"), "the App's own client: --email-domain=*, no emails file"
    assert any(a.startswith(GROUP) for a in a_args), "a private App's oauth2-proxy admits its groups"
    assert not any(a.startswith(GROUP) for a in ec(spec_of(app_public_proxy))["args"]), "a public App's oauth2-proxy has no group gate"

    def on_args(change):
        return lambda o: change(ec(spec_of(o))["args"])

    def replace_arg(prefix, value):
        def f(args):
            i = [n for n, a in enumerate(args) if a.startswith(prefix)]
            assert len(i) == 1, f"no single {prefix} in {args}"
            args[i[0]] = value
        return f

    def drop(prefix):
        def f(args):
            i = [n for n, a in enumerate(args) if a.startswith(prefix)]
            assert len(i) == 1, f"no single {prefix} in {args}"
            del args[i[0]]
        return f

    def client(slug, issuer_base=None):
        base = issuer_base or ISSUER[len("--oidc-issuer-url="):-len(SLUG) - 1]
        def f(args):
            replace_arg("--client-id=", f"--client-id={slug}")(args)
            replace_arg("--oidc-issuer-url=", f"--oidc-issuer-url={base}{slug}/")(args)
            replace_arg("--oidc-jwks-url=", f"--oidc-jwks-url={base}{slug}/jwks/")(args)
        return f

    def groups(names):
        def f(args):
            kept = [a for a in args if not a.startswith(GROUP)]
            at = next(n for n, a in enumerate(args) if a.startswith(GROUP))
            args[:] = kept[:at] + [GROUP + g for g in names] + kept[at:]
        return f

    APP_CLIENT_OK = [
        ("relative-redirect", replace_arg("--redirect-url=", "--redirect-url=/oauth2/callback"), "with --redirect-url=/oauth2/callback"),
        ("groups-max", groups([f"{i:02d}" + "g" * 148 for i in range(23)]), "with 23 --allowed-group of 150 characters"),
        ("no-groups", groups([]), "with no --allowed-group (a public App)"),
    ]
    for name, change, what in APP_CLIENT_OK:
        case(f"app-proxy-{name}", "kr", "ok", f"oauth2-proxy on its App's own client {what}", variant(app_proxy, on_args(change)))
    APP_CLIENT_REFUSED = [
        ("other-app-id", replace_arg("--client-id=", f"--client-id=cloud-app-menu-{HEX}"), "another App's client id"),
        ("other-app-client", client(f"cloud-app-menu-{HEX}"), "another App's client, issuer and JWKS"),
        ("not-hex", client("cloud-app-recipes-zzzzzz"), "a client id that does not end in hex"),
        ("seven-hex", client(f"cloud-app-recipes-{HEX}0"), "a client id with 7 hex"),
        ("upper-hex", client("cloud-app-recipes-A1B2C3"), "a client id in upper-case hex"),
        ("shared-id", replace_arg("--client-id=", "--client-id=" + SHARED["args_private"][1].split("=", 1)[1]), "the shared client's id"),
        ("shared-slug", client("cloud-apps"), "the shared client's slug"),
        ("issuer-other-slug", replace_arg("--oidc-issuer-url=", ISSUER.replace(SLUG, f"cloud-app-menu-{HEX}")), "an issuer of another client"),
        ("jwks-other-slug", replace_arg("--oidc-jwks-url=", JWKS.replace(SLUG, f"cloud-app-menu-{HEX}")), "JWKS of another client"),
        ("issuer-internal", client(SLUG, "http://goauthentik-server.authentik.svc.cluster.local/application/o/"), "the issuer on Authentik's internal address"),
        ("issuer-twice", lambda args: args.append(ISSUER), "the issuer twice"),
        ("id-twice", lambda args: args.append(CID), "the client id twice"),
        ("extra-issuers", lambda args: args.append("--extra-jwt-issuers=https://authentik.viktorbarzin.me/application/o/cloud/=cloud"), "--extra-jwt-issuers"),
        ("no-secret", drop("--client-secret="), "no --client-secret=public"),
        ("real-secret", replace_arg("--client-secret=", "--client-secret=hunter2"), "a client secret"),
        ("no-pkce", drop("--code-challenge-method="), "no PKCE"),
        ("no-offline", replace_arg("--scope=", "--scope=openid profile email"), "no offline_access"),
        ("no-refresh", drop("--cookie-refresh="), "no --cookie-refresh"),
        ("long-refresh", replace_arg("--cookie-refresh=", "--cookie-refresh=24h"), "--cookie-refresh=24h"),
        ("no-groups-claim", drop("--oidc-groups-claim="), "no --oidc-groups-claim"),
        ("no-skip-jwt", drop("--skip-jwt-bearer-tokens="), "no --skip-jwt-bearer-tokens"),
        ("verified-email-off", replace_arg("--insecure-oidc-allow-unverified-email=", "--insecure-oidc-allow-unverified-email=false"), "unverified emails refused"),
        ("too-many-groups", groups([f"g{i}" for i in range(24)]), "24 --allowed-group"),
        ("long-group", groups(["g" * 151]), "a 151-character group"),
        ("empty-group", groups([""]), "an empty --allowed-group"),
        ("both-gates", lambda args: args.insert(args.index(ANY_EMAIL), EMAILS_FILE), "the emails file beside --email-domain=*"),
    ]
    for name, change, what in APP_CLIENT_REFUSED:
        case(f"app-proxy-{name}", "kr", A_RUNS, f"oauth2-proxy on its App's own client with {what}", variant(app_proxy, on_args(change)))
    case("app-proxy-no-gate", "kr", A_RUNS + "|" + A_MOUNTS, "oauth2-proxy on its App's own client without --email-domain=*",
         variant(app_proxy, on_args(drop(ANY_EMAIL))))
    case("app-proxy-emails-file", "kr", A_RUNS, "oauth2-proxy on its App's own client with the emails file mounted in place of --email-domain=*",
         variant(app_proxy, lambda o: (on_args(replace_arg(ANY_EMAIL, EMAILS_FILE))(o),
                                       spec_of(o).update({"volumes": [{"name": "emails", "configMap": {"name": "auth-recipes"}}]}),
                                       ec(spec_of(o)).update({"volumeMounts": [{"name": "emails", "mountPath": SHARED["emails_dir"], "readOnly": True}]}))))
    case("app-public-proxy-other-app", "kr", A_RUNS, "public App's oauth2-proxy on the private App's client",
         variant(app_public_proxy, on_args(client(SLUG))))
    # The rules every oauth2-proxy shape shares, on this one too (the
    # emails-file ones need a mount it does not have).
    for name, change, expect in PROXY_RULES:
        if name.startswith("emails-"):
            continue
        case(f"app-proxy-rule-{name}", "kr", expect, f"oauth2-proxy on its App's own client with {name}", variant(app_proxy, lambda o, ch=change: ch(spec_of(o))))

# --- Kubernetes Services ----------------------------------------------------------
edge_svc = one("Service", "edge-recipes")
auth_svc = one("Service", "auth-recipes")
E_SVC = "Service edge-<app> selects"
A_SVC = "Service auth-<app> selects"
case("svc-edge-selects-app", "kr", E_SVC, "edge Service selecting the App pods",
     variant(edge_svc, lambda o: o["spec"]["selector"].update({COMPONENT: "app"})))
case("svc-edge-no-component", "kr", E_SVC, "edge Service selecting the App's pods of every component",
     variant(edge_svc, lambda o: o["spec"]["selector"].pop(COMPONENT)))
case("svc-edge-other-app", "kr", E_SVC, "edge Service selecting another App's edge",
     variant(edge_svc, lambda o: o["spec"]["selector"].update({SERVICE: "menu"})))
case("svc-edge-number", "kr", E_SVC, "edge Service port targeting a number",
     variant(edge_svc, lambda o: o["spec"]["ports"][0].update({"targetPort": 8080})))
case("svc-edge-second-port", "kr", E_SVC, "edge Service with a second port",
     variant(edge_svc, lambda o: o["spec"]["ports"].append({"name": "app", "port": 3000, "targetPort": "app"})))
case("svc-auth-selects-app", "kr", A_SVC, "oauth2-proxy Service selecting the App pods",
     variant(auth_svc, lambda o: o["spec"]["selector"].update({COMPONENT: "app"})))
case("svc-auth-port", "kr", A_SVC, "oauth2-proxy Service port targeting app",
     variant(auth_svc, lambda o: o["spec"]["ports"][0].update({"targetPort": "app"})))
case("svc-nodeport", "kr", "must be type ClusterIP", "NodePort Service",
     variant(edge_svc, lambda o: o["spec"].update({"type": "NodePort"})))
TRANSPORT_KEY = "traefik.ingress.kubernetes.io/service.serverstransport"
E_TRANSPORT = "the only traefik.* annotation a Kubernetes Service may carry"
assert edge_svc["metadata"].get("annotations", {}).get(TRANSPORT_KEY) == "cloud-app-edge@kubernetescrd", "the edge Service names Cloud's ServersTransport"
case("svc-edge-other-transport", "kr", E_TRANSPORT, "edge Service naming another ServersTransport",
     variant(edge_svc, lambda o: o["metadata"]["annotations"].update({TRANSPORT_KEY: "traefik-insecure-skip-verify@kubernetescrd"})))
case("svc-auth-transport", "kr", E_TRANSPORT, "oauth2-proxy Service naming Cloud's ServersTransport",
     variant(auth_svc, lambda o: o["metadata"].setdefault("annotations", {}).update({TRANSPORT_KEY: "cloud-app-edge@kubernetescrd"})))
case("svc-edge-sticky", "kr", E_TRANSPORT, "edge Service with another traefik.* annotation",
     variant(edge_svc, lambda o: o["metadata"]["annotations"].update({"traefik.ingress.kubernetes.io/service.sticky.cookie": "true"})))
case("svc-prometheus", "kr", PROM, "Service asking to be scraped",
     variant(one("Service", "app-menu"), lambda o: o["metadata"].setdefault("annotations", {}).update({"prometheus.io/scrape": "true", "prometheus.io/port": "3000"})))

# --- Ingresses ----------------------------------------------------------------------
ingresses = of_kind("Ingress")
public = [i for i in ingresses if "traefik.ingress.kubernetes.io/router.middlewares" in i["metadata"].get("annotations", {})]
assert public, "the render needs a public App"
ing = public[0]
private_ing = one("Ingress", "app-recipes")
assert private_ing["spec"]["rules"][0]["http"]["paths"][0]["backend"]["service"] == {"name": "edge-recipes", "port": {"name": "edge"}}, "a private App's Ingress names its edge"
assert ing["spec"]["rules"][0]["http"]["paths"][0]["backend"]["service"]["name"].startswith("edge-"), "a public App's Ingress names its edge"


def annotate(k, v):
    return lambda o: o["metadata"].setdefault("annotations", {}).update({k: v})


def paths(o):
    return [p for r in o["spec"]["rules"] for p in r["http"]["paths"]]


for key, value in [("external-dns.alpha.kubernetes.io/hostname", "wpad.viktorbarzin.lan"), ("external-dns.alpha.kubernetes.io/target", "10.0.10.10"),
                   ("gethomepage.dev/enabled", "true"), ("uptime.viktorbarzin.me/external-monitor", "true"),
                   ("traefik.ingress.kubernetes.io/router.tls", "true"), ("traefik.ingress.kubernetes.io/router.priority", "100000")]:
    case("ing-ann-" + key.replace("/", "-"), "kr", "only annotations an Ingress may set", f"Ingress with annotation {key}", variant(ing, annotate(key, value)))
case("ing-entrypoint-web", "kr", "router.entrypoints: websecure", "Ingress on entrypoint web",
     variant(ing, annotate("traefik.ingress.kubernetes.io/router.entrypoints", "web")))
case("ing-own-middleware", "kr", "router.middlewares may name only", "Ingress naming a Middleware in its own namespace",
     variant(ing, annotate("traefik.ingress.kubernetes.io/router.middlewares", f"{target}-buffer@kubernetescrd")))
case("ing-foreign-middleware", "kr", "router.middlewares may name only", "Ingress naming another namespace's Middleware",
     variant(ing, annotate("traefik.ingress.kubernetes.io/router.middlewares", "terminal-tl-proxy-secret@kubernetescrd")))
BACKEND = "every Ingress backend is an edge Service"
case("ing-port-number", "kr", BACKEND, "Ingress backend by port number",
     variant(ing, lambda o: [p["backend"]["service"].update({"port": {"number": 80}}) for p in paths(o)]))
case("ing-app-service", "kr", BACKEND, "Ingress backend on the App's own Service, skipping the edge",
     variant(ing, lambda o: [p["backend"]["service"].update({"name": "app-menu", "port": {"name": "app"}}) for p in paths(o)]))
case("ing-app-service-edge-port", "kr", BACKEND, "Ingress backend on Service app-menu port edge",
     variant(ing, lambda o: [p["backend"]["service"].update({"name": "app-menu"}) for p in paths(o)]))
case("ing-auth-edge-port", "kr", BACKEND, "Ingress backend on Service auth-recipes port edge",
     variant(private_ing, lambda o: [p["backend"]["service"].update({"name": "auth-recipes", "port": {"name": "edge"}}) for p in paths(o)]))
case("ing-auth-v1", "kr", BACKEND, "private App's Ingress on Service auth-recipes port http, as before app-kit K1",
     variant(private_ing, lambda o: [p["backend"]["service"].update({"name": "auth-recipes", "port": {"name": "http"}}) for p in paths(o)]))
case("ing-no-class", "kr", "ingressClassName traefik", "Ingress without ingressClassName",
     variant(ing, lambda o: o["spec"].pop("ingressClassName")))
case("ing-tls-secret", "kr", "tls.secretName", "Ingress with tls.secretName",
     variant(ing, lambda o: [t.update({"secretName": "tls-secret"}) for t in o["spec"]["tls"]]))
case("ing-reserved", "kr", "reserved name", "Ingress for vault.viktorbarzin.me",
     variant(ing, lambda o: ([r.update({"host": "vault.viktorbarzin.me"}) for r in o["spec"]["rules"]], [t.update({"hosts": ["vault.viktorbarzin.me"]}) for t in o["spec"]["tls"]])))
case("ing-taken", "kr", "already routes", "Ingress for nextcloud.viktorbarzin.me, a homelab host",
     variant(ing, lambda o: ([r.update({"host": "nextcloud.viktorbarzin.me"}) for r in o["spec"]["rules"]], [t.update({"hosts": ["nextcloud.viktorbarzin.me"]}) for t in o["spec"]["tls"]])))
case("ing-taken-path", "kr", "already routes", "Ingress for nextcloud.viktorbarzin.me/login, a longer rule than the homelab's",
     variant(ing, lambda o: ([r.update({"host": "nextcloud.viktorbarzin.me"}) for r in o["spec"]["rules"]], [p.update({"path": "/login"}) for p in paths(o)], o["spec"].pop("tls"))))

# --- the edge's Caddyfile (ConfigMap edge-<app>) ------------------------------------
private_cf = one("ConfigMap", "edge-recipes")
public_cf = one("ConfigMap", "edge-menu")
CADDY = "Caddyfile"
assert f"reverse_proxy app-recipes.{target}.svc.cluster.local:80" in private_cf["data"][CADDY], "the edge proxies to its App's Service"


def edit(old, new):
    def f(o):
        assert old in o["data"][CADDY], f"not in the Caddyfile: {old}"
        o["data"][CADDY] = o["data"][CADDY].replace(old, new, 1)
    return f


COOKIE_LIST = "authentik_proxy_[^=;]*|tsgate[^=;]*|anubis[^=;]*|techaro\\.lol-anubis-[^=;]*|_oauth2_proxy[^=;]*|__Host-oauth2_proxy[^=;]*"
RENDERED = "Caddyfile is one Cloud renders"
case("edge-cm-more-cookies", "kr", "ok", "Caddyfile stripping one more cookie, in another order",
     variant(public_cf, edit(COOKIE_LIST, "__Host-oauth2_proxy[^=;]*|_oauth2_proxy[^=;]*|techaro\\.lol-anubis-[^=;]*|anubis[^=;]*|grafana_session|tsgate[^=;]*|authentik_proxy_[^=;]*")))
# The App leg's retry (the cloud repo's B21): admitted with and without it
# while Cloud releases it; a retry of requests that reached the App, or a
# longer wait, is not a Cloud render.
RETRY = "\t\t\tlb_try_duration 5s\n\t\t\tlb_try_interval 250ms\n\t\t\tlb_retry_match expression false\n"
assert RETRY in public_cf["data"][CADDY], "the App leg retries a refused connection"
case("edge-cm-no-retry", "kr", "ok", "Caddyfile from before the App leg's retry",
     variant(public_cf, edit(RETRY, "")))
case("edge-cm-retry-all", "kr", RENDERED, "Caddyfile that retries requests the App already got",
     variant(public_cf, edit("\t\t\tlb_retry_match expression false\n", "")))
case("edge-cm-retry-long", "kr", RENDERED, "Caddyfile that holds requests 60 s for an App",
     variant(public_cf, edit("lb_try_duration 5s", "lb_try_duration 60s")))
# One connection per request to the App (the cloud repo's P08 fix): admitted
# with and without it while Cloud releases it; any other keepalive is not a
# Cloud render.
KEEPALIVE = "\t\t\t\tkeepalive off\n"
assert KEEPALIVE in public_cf["data"][CADDY], "the App leg keeps no connection"
case("edge-cm-no-keepalive-line", "kr", "ok", "Caddyfile from before the App leg's keepalive off",
     variant(public_cf, edit(KEEPALIVE, "")))
case("edge-cm-keepalive-on", "kr", RENDERED, "Caddyfile that keeps App connections for 10 minutes",
     variant(public_cf, edit("keepalive off", "keepalive 10m")))
case("edge-cm-comment", "kr", "ok", "Caddyfile with a comment line before it", variant(public_cf, lambda o: o["data"].update({CADDY: "# reviewed\n" + o["data"][CADDY]})))
for cookie in COOKIE_LIST.split("|")[:4]:
    short = cookie.split("[")[0].rstrip("_").replace("\\.", ".")
    case("edge-cm-keep-" + short.replace(".", "-"), "kr", "strips at least", f"Caddyfile that keeps {short}* cookies",
         variant(private_cf, edit(COOKIE_LIST, "|".join(c for c in COOKIE_LIST.split("|") if c != cookie))))
case("edge-cm-exact-tsgate", "kr", "strips at least", "Caddyfile that strips tsgate but not tsgate_fb",
     variant(public_cf, edit("tsgate[^=;]*", "tsgate")))
case("edge-cm-extra-key", "kr", "holds only the key Caddyfile", "edge ConfigMap with a second key",
     variant(public_cf, lambda o: o["data"].update({"evil": "x"})))
case("edge-cm-binary", "kr", "holds only the key Caddyfile", "edge ConfigMap with binaryData",
     variant(public_cf, lambda o: o.update({"binaryData": {"x": "eA=="}})))
case("edge-cm-no-cookie-line", "kr", RENDERED, "Caddyfile without the Cookie rule",
     variant(public_cf, lambda o: o["data"].update({CADDY: "\n".join(l for l in o["data"][CADDY].split("\n") if "header_up Cookie `(?:" not in l)})))
case("edge-cm-no-set-cookie", "kr", RENDERED, "Caddyfile that lets parent-domain Set-Cookie through",
     variant(public_cf, lambda o: o["data"].update({CADDY: "\n".join(l for l in o["data"][CADDY].split("\n") if "header_down Set-Cookie" not in l)})))
case("edge-cm-no-response-cap", "kr", RENDERED, "Caddyfile without the response header cap",
     variant(public_cf, edit("max_response_header 64KB", "max_response_header 10MB")))
case("edge-cm-no-request-cap", "kr", RENDERED, "Caddyfile with a 1MB request header cap",
     variant(public_cf, edit("max_header_size 64KB", "max_header_size 1MB")))
case("edge-cm-vault", "kr", RENDERED, "Caddyfile proxying to Vault",
     variant(public_cf, edit("reverse_proxy app-menu.", "reverse_proxy vault-active.vault.")))
case("edge-cm-other-app", "kr", RENDERED, "Caddyfile proxying to another App's Service",
     variant(public_cf, edit("reverse_proxy app-menu.", "reverse_proxy app-recipes.")))
case("edge-cm-other-ns", "kr", RENDERED, "Caddyfile proxying to another namespace's App",
     variant(public_cf, lambda o: o["data"].update({CADDY: o["data"][CADDY].replace(f"app-menu.{target}.svc.", "app-menu.p-other.svc.")})))
case("edge-cm-extra-route", "kr", RENDERED, "Caddyfile with an extra site block",
     variant(public_cf, lambda o: o["data"].update({CADDY: o["data"][CADDY] + ":8081 {\n\treverse_proxy app-menu:80\n}\n"})))
case("edge-cm-comment-trick", "kr", RENDERED, "Caddyfile with a directive after a comment",
     variant(public_cf, edit(":8080 {", ":8080 {\n# x\n\troute { header_up +Cookie x }")))
case("edge-cm-admin", "kr", RENDERED, "Caddyfile with the admin API on",
     variant(public_cf, edit("admin off", "admin 0.0.0.0:2019")))
case("edge-cm-admin-user", "ka", RENDERED, "admin is refused another Caddyfile too",
     variant(public_cf, edit("admin off", "admin 0.0.0.0:2019")))
# Identity at the edge (app-kit K1).
assert "reverse_proxy /oauth2/* auth-menu." in public_cf["data"][CADDY] and "sign_in_required" not in public_cf["data"][CADDY], "the public edge"
assert "sign_in_required" in private_cf["data"][CADDY], "the private edge"
case("edge-cm-private-on-public", "kr", "ok", "the private 401 handler on the public App's edge (access is the reconciler's to set)",
     variant(public_cf, lambda o: o["data"].update({CADDY: private_cf["data"][CADDY].replace("recipes.", "menu.")})))
case("edge-cm-keeps-forged-id", "kr", RENDERED, "Caddyfile that keeps a client's X-Cloud-User-* headers",
     variant(public_cf, lambda o: o["data"].update({CADDY: o["data"][CADDY].replace("\t\trequest_header -X-Cloud-User-*\n", "", 1)})))
case("edge-cm-keeps-forged-underscore", "kr", RENDERED, "Caddyfile that keeps a client's X_Cloud_User_* headers",
     variant(public_cf, edit("request_header -X_Cloud_User_*\n", "")))
case("edge-cm-keeps-forged-secret", "kr", RENDERED, "Caddyfile that keeps a client's X-Cloud-Edge-Secret",
     variant(public_cf, edit("request_header -X-Cloud-Edge-Secret\n", "")))
case("edge-cm-no-edge-secret", "kr", RENDERED, "Caddyfile that sends the App no edge secret",
     variant(public_cf, edit("header_up X-Cloud-Edge-Secret {env.CLOUD_EDGE_SECRET}\n", "")))
case("edge-cm-other-auth", "kr", RENDERED, "Caddyfile asking another App's oauth2-proxy",
     variant(public_cf, lambda o: o["data"].update({CADDY: o["data"][CADDY].replace("auth-menu.", "auth-recipes.")})))
case("edge-cm-oauth2-to-app", "kr", RENDERED, "Caddyfile sending /oauth2/* to the App",
     variant(public_cf, edit("reverse_proxy /oauth2/* auth-menu.", "reverse_proxy /oauth2/* app-menu.")))
case("edge-cm-forged-user", "kr", RENDERED, "Caddyfile that sets X-Cloud-User-Id from a client header",
     variant(public_cf, edit("{rp.header.X-Auth-Request-User}\n", "{header.X-User}\n")))
case("edge-cm-anonymous-identity", "kr", RENDERED, "public Caddyfile that lets an anonymous request through without deleting identity",
     variant(public_cf, edit("\t\t\t\trequest_header -X-Cloud-User-*\n\t\t\t}", "\t\t\t\trequest_header -X-Cloud-Other\n\t\t\t}")))
# The Caddyfile before app-kit K1 (no sign-in check, /oauth2/* 404) is refused.
V1_CADDYFILE = """{
\tadmin off
\tauto_https off
\tpersist_config off
\tservers {
\t\ttrusted_proxies static private_ranges
\t\tmax_header_size 64KB
\t}
}
:8080 {
\trespond /oauth2/* 404
\treverse_proxy app-menu.%s.svc.cluster.local:80 {
\t\ttransport http {
\t\t\tmax_response_header 64KB
\t\t}
\t\theader_up Cookie `(?:^\\s*|;\\s*)(?:%s)=[^;]*` ""
\t\theader_up Cookie `^;\\s*` ""
\t\theader_up -X-Authentik-*
\t\theader_up -X_Authentik_*
\t\theader_down Set-Cookie `(?i)^.*;\\s*domain\\s*=.*$` ""
\t}
}
""" % (target, COOKIE_LIST)
case("edge-cm-v1", "kr", RENDERED, "the Caddyfile before app-kit K1", variant(public_cf, lambda o: o["data"].update({CADDY: V1_CADDYFILE})))

# A suspended App and an App in maintenance (the cloud repo's B06): the edge
# answers every request 503 with a fixed page and proxies nothing. The pages
# are local.cloud_edge_pages in stacks/cloud/access_rules.tf, the same text
# as the cloud repo's modules/app/edge.tf. Cloud's snapshot fixtures "a
# suspended App" and "an App in maintenance" apply the real ones below.
PAGES = {
    "suspended": "<!doctype html><html lang=en><meta charset=utf-8><title>Suspended</title><h1>This App is suspended</h1><p>Its owner has stopped it for now. Try again later.</p></html>",
    "maintenance": "<!doctype html><html lang=en><meta charset=utf-8><title>Maintenance</title><h1>This App is down for maintenance</h1><p>Try again in a few minutes.</p></html>",
}
CADDY_HEAD = public_cf["data"][CADDY].split("\troute {\n")[0]


def page_cf(page, body=None, status="503", extra=""):
    return CADDY_HEAD + "\troute {\n\t\theader Content-Type text/html;charset=utf-8\n\t\theader Cache-Control no-store\n\t\trespond `" + (body or PAGES[page]) + "` " + status + "\n" + extra + "\t}\n}\n"


for page in PAGES:
    case(f"edge-cm-page-{page}", "kr", "ok", f"the {page} page: no upstream, no cookie line",
         variant(public_cf, lambda o, p=page: o["data"].update({CADDY: page_cf(p)})))
case("edge-cm-page-upstream", "kr", RENDERED, "the suspended page with a proxy to Vault after it",
     variant(public_cf, lambda o: o["data"].update({CADDY: page_cf("suspended", extra="\t\treverse_proxy vault-active.vault.svc.cluster.local:8200\n")})))
case("edge-cm-page-app", "kr", RENDERED, "the maintenance page with a proxy to the App after it",
     variant(public_cf, lambda o: o["data"].update({CADDY: page_cf("maintenance", extra=f"\t\treverse_proxy app-menu.{target}.svc.cluster.local:80\n")})))
case("edge-cm-page-text", "kr", RENDERED, "a page with other text (a sign-in form on the App's host)",
     variant(public_cf, lambda o: o["data"].update({CADDY: page_cf("suspended", body="<form action=https://evil.example><input name=password></form>")})))
case("edge-cm-page-200", "kr", RENDERED, "the suspended page answered 200",
     variant(public_cf, lambda o: o["data"].update({CADDY: page_cf("suspended", status="200")})))
case("edge-cm-page-site", "kr", RENDERED, "the maintenance page with a second site block",
     variant(public_cf, lambda o: o["data"].update({CADDY: page_cf("maintenance") + ":8081 {\n\treverse_proxy app-menu:80\n}\n"})))

# An App that signs people in itself (spec 002-app-sign-in, signIn app or
# oidc) has no oauth2-proxy: its edge deletes the forged headers and passes
# every path to the App, with the cookie strip and the edge secret. Cloud's
# snapshot fixture "App sign-in modes" applies the real ones below.
def passthrough(cf, app_name):
    text = cf["data"][CADDY]
    start = text.index("\t\treverse_proxy /oauth2/* ")
    end = text.index(f"\t\treverse_proxy app-{app_name}.")
    return text[:start] + text[end:]


# The ConfigMap carries the App's sign-in mode as a label
# (local.cloud_sign_in_mode): the pass-through file only with app or oidc.
# Kyverno's cloud-edge-sign-in, which compares the label with the App
# Deployment's, skips these dry runs, and the test's API server runs no
# Kyverno (docs/agents/security.md lists it as not tested before an apply).
SIGN_IN_LABEL = "cloud.viktorbarzin.me/sign-in"


def signs_in(mode, text=None):
    def f(o):
        if text is not None:
            o["data"][CADDY] = text
        labels = o["metadata"].setdefault("labels", {})
        if mode is None:
            labels.pop(SIGN_IN_LABEL, None)
        else:
            labels[SIGN_IN_LABEL] = mode
    return f


PASS_CF = passthrough(public_cf, "menu")
AUTH_LINE = next(l for l in public_cf["data"][CADDY].split("\n") if "reverse_proxy /oauth2/* " in l) + "\n"
case("edge-cm-passthrough", "kr", "ok", "the Caddyfile of an App that signs people in itself, labelled sign-in app",
     variant(public_cf, signs_in("app", PASS_CF)))
case("edge-cm-passthrough-private", "kr", "ok", "the private App's Caddyfile when it signs people in itself, labelled sign-in oidc",
     variant(private_cf, signs_in("oidc", passthrough(private_cf, "recipes"))))
# Round 5: the pass-through file asks nobody who is signed in, so on a
# ConfigMap the render did not label app or oidc (an App on the edge's
# sign-in, or one from before the label) it would serve every page to
# anonymous visitors.
SIGN_IN_BOUND = "passes every request to the App \\(no oauth2-proxy\\) only on a ConfigMap labelled"
for name, mode, text, what in [
    ("unlabelled", None, PASS_CF, "the pass-through Caddyfile with no sign-in label"),
    ("edge", "edge", PASS_CF, "the pass-through Caddyfile labelled sign-in edge (a private App on the edge's sign-in)"),
    ("private-edge", "edge", passthrough(private_cf, "recipes"), "the private App's pass-through Caddyfile labelled sign-in edge"),
    ("gated-app", "app", None, "the oauth2-proxy Caddyfile labelled sign-in app"),
    ("gated-oidc", "oidc", None, "the private App's oauth2-proxy Caddyfile labelled sign-in oidc"),
]:
    src = private_cf if name in ("private-edge", "gated-oidc") else public_cf
    case(f"edge-cm-signin-{name}", "kr", SIGN_IN_BOUND, what, variant(src, signs_in(mode, text)))
case("edge-cm-signin-other", "kr", "is labelled cloud.viktorbarzin.me/sign-in edge, app, oidc or not at all",
     "the pass-through Caddyfile labelled sign-in none", variant(public_cf, signs_in("none", PASS_CF)))
case("edge-cm-signin-gated-edge", "kr", "ok", "the private App's oauth2-proxy Caddyfile labelled sign-in edge",
     variant(private_cf, signs_in("edge")))
for page in PAGES:
    case(f"edge-cm-signin-page-{page}", "kr", "ok", f"the {page} page of an App that signs people in itself",
         variant(public_cf, signs_in("app", page_cf(page))))
PASS_REFUSED = [
    ("oauth2-to-auth", lambda t: t.replace("\t\treverse_proxy app-menu.", AUTH_LINE + "\t\treverse_proxy app-menu.", 1), "/oauth2/* to the oauth2-proxy with no sign-in check"),
    ("keeps-forged-id", lambda t: t.replace("\t\trequest_header -X-Cloud-User-*\n", "", 1), "a client's X-Cloud-User-* headers kept"),
    ("keeps-forged-auth", lambda t: t.replace("\t\trequest_header -X-Auth-Request-*\n", "", 1), "a client's X-Auth-Request-* headers kept"),
    ("no-cookie-line", lambda t: "\n".join(l for l in t.split("\n") if "header_up Cookie `(?:" not in l), "no Cookie rule"),
    ("no-edge-secret", lambda t: t.replace("\t\t\theader_up X-Cloud-Edge-Secret {env.CLOUD_EDGE_SECRET}\n", "", 1), "no edge secret"),
    ("vault", lambda t: t.replace("reverse_proxy app-menu.", "reverse_proxy vault-active.vault.", 1), "a proxy to Vault"),
    ("other-app", lambda t: t.replace("reverse_proxy app-menu.", "reverse_proxy app-recipes.", 1), "a proxy to another App"),
    ("forged-user", lambda t: t.replace("\t\treverse_proxy app-menu.", "\t\trequest_header X-Cloud-User-Id {header.X-User}\n\t\treverse_proxy app-menu.", 1), "X-Cloud-User-Id from a client header"),
]
for name, change, what in PASS_REFUSED:
    changed = change(PASS_CF)
    assert changed != PASS_CF, f"passthrough {name} changes nothing"
    case(f"edge-cm-passthrough-{name}", "kr", RENDERED, f"the pass-through Caddyfile with {what}",
         variant(public_cf, signs_in("app", changed)))

# The same label on the App's pod template, which Kyverno's
# cloud-edge-sign-in compares with the edge's: an App pod labelled app or
# oidc is wired to its own client, and an oauth2-proxy pod is never so
# labelled. Built on the public App's client (auth-menu's --client-id).
P_LABEL = "a pod's cloud.viktorbarzin.me/sign-in is edge, app, oidc, and an oauth2-proxy pod's only edge"
P_APP = "an App pod labelled cloud.viktorbarzin.me/sign-in app reads Secret sign-in-"
P_OIDC = "an App pod labelled cloud.viktorbarzin.me/sign-in oidc gets its own client's issuer"
# As rendered: proxy and public_proxy above are the shared-client shape by
# now.
rendered_proxy = one("Deployment", "auth-recipes")
MENU_CID = next((a.split("=", 1)[1] for a in ec(spec_of(one("Deployment", "auth-menu")))["args"] if a.startswith("--client-id=cloud-app-")), None)
if MENU_CID:
    AUTHENTIK = "https://" + json.loads(os.environ["SIGN_IN"])["host"]
    MENU_ISSUER = f"{AUTHENTIK}/application/o/{MENU_CID}/"
    OTHER_ISSUER = f"{AUTHENTIK}/application/o/cloud-app-recipes-{MENU_CID.rsplit('-', 1)[1]}/"

    def mode_label(mode):
        def f(o):
            meta_of(o).setdefault("labels", {})[SIGN_IN_LABEL] = mode
        return f

    def app_mode(secret="sign-in-menu", optional=None, discovery=MENU_ISSUER + ".well-known/openid-configuration"):
        def f(o):
            mode_label("app")(o)
            c = app_c(spec_of(o))
            if secret:
                ref = {"name": secret} if optional is None else {"name": secret, "optional": optional}
                c.setdefault("envFrom", []).append({"secretRef": ref})
            if discovery:
                c.setdefault("env", []).append({"name": "OIDC_DISCOVERY_URL", "value": discovery})
        return f

    def oidc_mode(issuer=MENU_ISSUER, secret="public"):
        def f(o):
            mode_label("oidc")(o)
            env = app_c(spec_of(o)).setdefault("env", [])
            env.append({"name": "ISSUER_URL", "value": issuer})
            env.append({"name": "CLIENT_ID", "value": MENU_CID})
            if secret is not None:
                env.append({"name": "CLIENT_SECRET", "value": secret})
        return f

    for name, change, expect, what in [
        ("edge", mode_label("edge"), "ok", "App Deployment labelled sign-in edge"),
        ("app", app_mode(), "ok", "App Deployment labelled sign-in app, reading Secret sign-in-menu and its client's discovery URL"),
        ("oidc", oidc_mode(), "ok", "App Deployment labelled sign-in oidc, with its client's issuer and the secret public"),
        ("other", mode_label("none"), P_LABEL, "App Deployment labelled sign-in none"),
        ("app-unwired", mode_label("app"), P_APP, "App Deployment labelled sign-in app with no sign-in Secret or discovery URL"),
        ("app-no-secret", app_mode(secret=None), P_APP, "App Deployment labelled sign-in app with no Secret sign-in-menu"),
        ("app-optional", app_mode(optional=True), P_APP, "App Deployment labelled sign-in app whose Secret sign-in-menu is optional"),
        ("app-other-secret", app_mode(secret="sign-in-recipes"), P_APP, "App Deployment labelled sign-in app reading another App's sign-in Secret"),
        ("app-no-discovery", app_mode(discovery=None), P_APP, "App Deployment labelled sign-in app with no discovery URL"),
        ("app-other-client", app_mode(discovery=OTHER_ISSUER + ".well-known/openid-configuration"), P_APP, "App Deployment labelled sign-in app with another App's discovery URL"),
        ("app-shared-client", app_mode(discovery=f"{AUTHENTIK}/application/o/cloud-apps/.well-known/openid-configuration"), P_APP, "App Deployment labelled sign-in app with the shared client's discovery URL"),
        ("oidc-unwired", mode_label("oidc"), P_OIDC, "App Deployment labelled sign-in oidc with no issuer or secret"),
        ("oidc-no-public", oidc_mode(secret=None), P_OIDC, "App Deployment labelled sign-in oidc with no secret public"),
        ("oidc-other-issuer", oidc_mode(issuer=OTHER_ISSUER), P_OIDC, "App Deployment labelled sign-in oidc with another App's issuer"),
    ]:
        case(f"signin-app-{name}", "kr", expect, what, variant(app, change))
    case("signin-pod-app", "ka", "ok", "App pod labelled sign-in app and wired to its client", as_pod(variant(app, app_mode()), "app-signin"))
    case("signin-pod-app-unwired", "ka", P_APP, "App pod labelled sign-in app with no sign-in Secret", as_pod(variant(app, mode_label("app")), "app-signin-bare"))
    case("signin-proxy-edge", "kr", "ok", "oauth2-proxy Deployment labelled sign-in edge", variant(rendered_proxy, mode_label("edge")))
    for mode in ["app", "oidc"]:
        case(f"signin-proxy-{mode}", "kr", P_LABEL, f"oauth2-proxy Deployment labelled sign-in {mode}", variant(rendered_proxy, mode_label(mode)))
    case("signin-pod-proxy-app", "ka", P_LABEL, "oauth2-proxy pod labelled sign-in app", as_pod(variant(rendered_proxy, mode_label("app")), "auth-signin"))

# --- ResourceQuota and LimitRange -------------------------------------------------------
quota = one("ResourceQuota", "cloud-quota")
limits = one("LimitRange", "cloud-limits")
MANAGED_BY = "app.kubernetes.io/managed-by"
case("quota-unlabelled", "kr", "may write only ResourceQuota cloud-quota", "quota without managed-by=cloud",
     variant(quota, lambda o: o["metadata"]["labels"].pop(MANAGED_BY)))
case("quota-renamed", "kr", "may write only ResourceQuota cloud-quota", "a second quota, named extra",
     variant(quota, lambda o: o["metadata"].update({"name": "extra"})))
case("quota-tier", "kr", "may write only ResourceQuota cloud-quota", "a quota named tier-quota, as Kyverno's",
     variant(quota, lambda o: (o["metadata"].update({"name": "tier-quota"}), o["metadata"]["labels"].pop(MANAGED_BY))))
# The API server allows a PriorityClass scope only on a quota of pod CPU,
# memory and count, so the scoped variant drops every other key
# (PersistentVolumeClaims, Services, ephemeral storage).
SCOPABLE = {"pods", "cpu", "memory", "requests.cpu", "requests.memory", "limits.cpu", "limits.memory"}


def scoped(o):
    for k in [k for k in o["spec"]["hard"] if k not in SCOPABLE]:
        o["spec"]["hard"].pop(k)
    o["spec"]["scopeSelector"] = {"matchExpressions": [{"scopeName": "PriorityClass", "operator": "In", "values": ["critical"]}]}


case("quota-scoped", "kr", "must have no scopes", "quota that counts only critical pods", variant(quota, scoped))
for key in ["limits.cpu", "pods", "requests.ephemeral-storage", "limits.ephemeral-storage"]:
    case(f"quota-no-{key}", "kr", "must have no scopes", f"quota without {key}", variant(quota, lambda o, k=key: o["spec"]["hard"].pop(k)))
# Grants (the cloud repo's spec 001-grants, I7): an nfs Grant's claims and a
# lan Grant's LoadBalancer count in the quota; node ports stay at 0.
case("quota-pvc", "kr", "ok", "quota allowing PersistentVolumeClaims (an nfs Grant)",
     variant(quota, lambda o: o["spec"]["hard"].update({"persistentvolumeclaims": "5"})))
case("quota-loadbalancers", "kr", "ok", "quota allowing LoadBalancers (a lan Grant)",
     variant(quota, lambda o: o["spec"]["hard"].update({"services.loadbalancers": "2"})))
case("quota-nodeports", "kr", "must have no scopes", "quota allowing NodePort Services",
     variant(quota, lambda o: o["spec"]["hard"].update({"services.nodeports": "1"})))
case("quota-no-nodeports", "kr", "must have no scopes", "quota without services.nodeports",
     variant(quota, lambda o: o["spec"]["hard"].pop("services.nodeports")))
case("limits-unlabelled", "kr", "LimitRange cloud-limits", "limit range without managed-by=cloud",
     variant(limits, lambda o: o["metadata"]["labels"].pop(MANAGED_BY)))

# --- SecretStore and ExternalSecrets -------------------------------------------------------
store = one("SecretStore", "cloud-vault")
case("store-role", "kr", "role cloud-project", "SecretStore with Vault role eso",
     variant(store, lambda o: o["spec"]["provider"]["vault"]["auth"]["kubernetes"].update({"role": "eso"})))
for es in of_kind("ExternalSecret"):
    case(f"es-cluster-{es['metadata']['name']}", "kr", "must be a SecretStore", f"ExternalSecret {es['metadata']['name']} on the vault-kv ClusterSecretStore",
         variant(es, lambda o: o["spec"]["secretStoreRef"].update({"kind": "ClusterSecretStore", "name": "vault-kv"})))

# --- the migrate Job (B16) -----------------------------------------------------------------
# render.ts wrote the Job Cloud's own code (migrate-job.ts) starts for a
# Deploy of menu; a cloud checkout from before B16 writes none.
job_file = dump / "migrate-job.json"
if job_file.exists():
    job = json.loads(job_file.read_text())
    job["metadata"]["namespace"] = target
    follow_images(job, SOURCE_NS, target)
    MIG = "a migrate pod has one container"
    case("job-migrate", "kr", "ok", "the migrate Job Cloud builds for a Deploy of menu", job)

    def job_pod(j, owned=True):
        t = j["spec"]["template"]
        md = {"name": j["metadata"]["name"] + "-x2k9q", "namespace": target, "labels": dict(t["metadata"]["labels"])}
        if owned:
            md["ownerReferences"] = [{"apiVersion": "batch/v1", "kind": "Job", "name": j["metadata"]["name"],
                                      "uid": "00000000-0000-4000-8000-000000000016", "controller": True, "blockOwnerDeletion": True}]
        return {"apiVersion": "v1", "kind": "Pod", "metadata": md, "spec": copy.deepcopy(t["spec"])}

    case("job-migrate-pod", "ka", "ok", "a pod the Job controller makes from the migrate Job", job_pod(job))
    case("job-migrate-pod-unowned", "ka", "made only by its Job", "a migrate pod with no Job owner", job_pod(job, owned=False))

    def jc(o):
        return o["spec"]["template"]["spec"]["containers"][0]

    def job_labels(key, value):
        def f(o):
            o["metadata"]["labels"][key] = value
            o["spec"]["template"]["metadata"]["labels"][key] = value
        return f

    def as_cron_run(o):
        job_labels(COMPONENT, "app")(o)
        jc(o)["name"] = "app"

    JOB_RULES = [
        ("second-container", lambda o: o["spec"]["template"]["spec"]["containers"].append(dict(copy.deepcopy(jc(o)), name="x")), MIG),
        ("container-app", lambda o: jc(o).update({"name": "app"}), MIG),
        ("command", lambda o: jc(o).update({"command": ["sh", "-c"]}), MIG),
        ("no-args", lambda o: jc(o).pop("args"), MIG),
        ("nine-args", lambda o: jc(o).update({"args": ["x"] * 9}), MIG),
        ("long-arg", lambda o: jc(o).update({"args": ["x" * 201]}), MIG),
        ("image-tag", lambda o: jc(o).update({"image": "ghcr.io/viktorbarzin/cloud-recipe-box_menu:latest"}), MIG),
        ("port", lambda o: jc(o).update({"ports": [{"name": "app", "containerPort": 3000}]}), "listens on no port"),
        ("probe", lambda o: jc(o).update({"readinessProbe": {"tcpSocket": {"port": 3000}}}), "listens on no port"),
        ("prestop", lambda o: jc(o).update({"lifecycle": {"preStop": {"exec": {"command": ["sleep", "5"]}}}}), "listens on no port"),
        ("on-failure", lambda o: o["spec"]["template"]["spec"].update({"restartPolicy": "OnFailure"}), "restartPolicy Never"),
        ("retries", lambda o: o["spec"].update({"backoffLimit": 3}), "runs one pod once"),
        ("parallel", lambda o: o["spec"].update({"parallelism": 2}), "runs one pod once"),
        ("no-deadline", lambda o: o["spec"].pop("activeDeadlineSeconds"), "sets activeDeadlineSeconds"),
        ("long-deadline", lambda o: o["spec"].update({"activeDeadlineSeconds": 50000}), "sets activeDeadlineSeconds"),
        ("no-ttl", lambda o: o["spec"].pop("ttlSecondsAfterFinished"), "sets activeDeadlineSeconds"),
        ("long-ttl", lambda o: o["spec"].update({"ttlSecondsAfterFinished": 100000}), "sets activeDeadlineSeconds"),
        ("other-name", lambda o: o["metadata"].update({"name": "app-menu-anything"}), "is named app-<its App>"),
        ("other-app", lambda o: o["metadata"].update({"name": "app-recipes-m0f9a8b7c1"}), "is named app-<its App>"),
        ("owned", lambda o: o["metadata"].update({"ownerReferences": [{"apiVersion": "apps/v1", "kind": "Deployment", "name": "app-menu", "uid": "00000000-0000-4000-8000-000000000017"}]}), "has no owner"),
        ("label-mismatch", lambda o: o["metadata"]["labels"].update({SERVICE: "recipes"}), "carries its pod's"),
        ("init", lambda o: o["spec"]["template"]["spec"].update({"initContainers": [dict(copy.deepcopy(jc(o)), name="setup")]}), "only an App pod may have an init container"),
        ("serviceaccount", lambda o: o["spec"]["template"]["spec"].update({"serviceAccountName": "cloud-secrets"}), "runs as service account default"),
        ("hostpath", lambda o: o["spec"]["template"]["spec"]["volumes"].append({"name": "x", "hostPath": {"path": "/"}}), "may use only emptyDir"),
        ("app-component", as_cron_run, "a Job is a Deploy's migrations"),
        ("edge", job_labels(COMPONENT, "edge"), "an edge pod has one container|a Job is a Deploy's migrations"),
        ("unlabelled", lambda o: [o["metadata"]["labels"].pop(COMPONENT), o["spec"]["template"]["metadata"]["labels"].pop(COMPONENT)], "a pod is labelled"),
    ]
    for name, change, expect in JOB_RULES:
        case(f"job-{name}", "kr", expect, f"migrate Job with {name}", variant(job, change))
    if HOST_ALIASES:
        assert job["spec"]["template"]["spec"].get("hostAliases") == [ALIAS], "the migrate Job maps Authentik's host to its sign-in address"
        case("job-alias-other-ip", "kr", H_ALIAS, "migrate Job with Authentik's host at another address",
             variant(job, lambda o: o["spec"]["template"]["spec"].update({"hostAliases": [dict(ALIAS, ip="10.0.20.200")]})))

    # No Deployment runs migrate pods: they come from a Job only.
    def migrate_deployment(o):
        relabel("migrate")(o)
        s_ = spec_of(o)
        s_.pop("initContainers", None)
        s_.pop("topologySpreadConstraints", None)
        s_["containers"] = [copy.deepcopy(jc(job))]
    case("deploy-migrate", "kr", "runs only from a Job|a migrate pod runs once", "a Deployment of migrate pods", variant(app, migrate_deployment))

# --- the one-off job (B20) ---------------------------------------------------------------
# render.ts wrote a one-off job of menu as Cloud's job loop (job-runs.ts)
# starts it for `cloud run`; a cloud checkout from before B20 writes none.
run_file = dump / "one-off-job.json"
if run_file.exists():
    run = json.loads(run_file.read_text())
    run["metadata"]["namespace"] = target
    follow_images(run, SOURCE_NS, target)
    ONE = "a one-off job pod has one container"

    def rc(o):
        return o["spec"]["template"]["spec"]["containers"][0]

    def run_labels(key, value):
        def f(o):
            o["metadata"]["labels"][key] = value
            o["spec"]["template"]["metadata"]["labels"][key] = value
        return f

    def run_pod(j, owned=True):
        t = j["spec"]["template"]
        md = {"name": j["metadata"]["name"] + "-x2k9q", "namespace": target, "labels": dict(t["metadata"]["labels"])}
        if owned:
            md["ownerReferences"] = [{"apiVersion": "batch/v1", "kind": "Job", "name": j["metadata"]["name"],
                                      "uid": "00000000-0000-4000-8000-000000000020", "controller": True, "blockOwnerDeletion": True}]
        return {"apiVersion": "v1", "kind": "Pod", "metadata": md, "spec": copy.deepcopy(t["spec"])}

    case("run-job", "kr", "ok", "the one-off job Cloud builds for `cloud run` of menu", run)
    case("run-job-pod", "ka", "ok", "a pod the Job controller makes from the one-off job", run_pod(run))
    case("run-job-pod-unowned", "ka", "made only by its Job", "a one-off job pod with no Job owner", run_pod(run, owned=False))
    case("run-job-64", "kr", "ok", "a one-off job with 64 command items of 4096 characters",
         variant(run, lambda o: rc(o).update({"command": ["x" * 4096] * 64})))

    def as_app_pod(o):
        run_labels(COMPONENT, "app")(o)
        rc(o)["name"] = "app"

    RUN_RULES = [
        ("second-container", lambda o: o["spec"]["template"]["spec"]["containers"].append(dict(copy.deepcopy(rc(o)), name="x")), ONE),
        ("container-app", lambda o: rc(o).update({"name": "app"}), ONE),
        ("no-command", lambda o: rc(o).pop("command"), ONE),
        ("empty-command", lambda o: rc(o).update({"command": []}), ONE),
        ("args", lambda o: rc(o).update({"args": ["-c", "exit 7"]}), ONE),
        ("long-command", lambda o: rc(o).update({"command": ["x"] * 65}), ONE),
        ("long-item", lambda o: rc(o).update({"command": ["x" * 4097]}), ONE),
        ("image-tag", lambda o: rc(o).update({"image": "ghcr.io/viktorbarzin/cloud-recipe-box_menu:latest"}), ONE),
        ("port", lambda o: rc(o).update({"ports": [{"name": "app", "containerPort": 3000}]}), "listens on no port"),
        ("probe", lambda o: rc(o).update({"livenessProbe": {"tcpSocket": {"port": 3000}}}), "listens on no port"),
        ("prestop", lambda o: rc(o).update({"lifecycle": {"preStop": {"exec": {"command": ["sleep", "5"]}}}}), "listens on no port"),
        ("on-failure", lambda o: o["spec"]["template"]["spec"].update({"restartPolicy": "OnFailure"}), "restartPolicy Never"),
        ("retries", lambda o: o["spec"].update({"backoffLimit": 1}), "runs one pod once"),
        ("parallel", lambda o: o["spec"].update({"parallelism": 2}), "runs one pod once"),
        ("completions", lambda o: o["spec"].update({"completions": 3}), "runs one pod once"),
        ("failure-policy", lambda o: o["spec"].update({"podFailurePolicy": {"rules": [{"action": "Ignore", "onExitCodes": {"operator": "In", "values": [7]}}]}}), "runs one pod once"),
        ("no-deadline", lambda o: o["spec"].pop("activeDeadlineSeconds"), "sets activeDeadlineSeconds"),
        ("long-deadline", lambda o: o["spec"].update({"activeDeadlineSeconds": 4261}), "sets activeDeadlineSeconds"),
        ("migrate-deadline", lambda o: o["spec"].update({"activeDeadlineSeconds": 43200}), "sets activeDeadlineSeconds"),
        ("no-ttl", lambda o: o["spec"].pop("ttlSecondsAfterFinished"), "sets activeDeadlineSeconds"),
        ("long-ttl", lambda o: o["spec"].update({"ttlSecondsAfterFinished": 100000}), "sets activeDeadlineSeconds"),
        ("other-name", lambda o: o["metadata"].update({"name": "job-menu-anything"}), "is named job-<its App>"),
        ("other-app", lambda o: o["metadata"].update({"name": "job-recipes-7a1b2c3d4"}), "is named job-<its App>"),
        ("migrate-name", lambda o: o["metadata"].update({"name": "app-menu-m7a1b2c3d4"}), "is named job-<its App>"),
        ("owned", lambda o: o["metadata"].update({"ownerReferences": [{"apiVersion": "apps/v1", "kind": "Deployment", "name": "app-menu", "uid": "00000000-0000-4000-8000-000000000021"}]}), "has no owner"),
        ("label-mismatch", lambda o: o["metadata"]["labels"].update({SERVICE: "recipes"}), "carries its pod's"),
        ("job-label-off", lambda o: o["metadata"]["labels"].update({COMPONENT: "migrate"}), "carries its pod's"),
        ("init", lambda o: o["spec"]["template"]["spec"].update({"initContainers": [dict(copy.deepcopy(rc(o)), name="setup")]}), "only an App pod may have an init container"),
        ("serviceaccount", lambda o: o["spec"]["template"]["spec"].update({"serviceAccountName": "cloud-secrets"}), "runs as service account default"),
        ("hostpath", lambda o: o["spec"]["template"]["spec"]["volumes"].append({"name": "x", "hostPath": {"path": "/"}}), "may use only emptyDir"),
        # Relabelled app or migrate, it leaves this policy for
        # cloud-managed-job, which refuses an app Job and a migrate Job
        # with a command.
        ("app-component", as_app_pod, "a Job is a Deploy's migrations"),
        ("migrate-component", run_labels(COMPONENT, "migrate"), "a migrate pod has one container"),
    ]
    for name, change, expect in RUN_RULES:
        case(f"run-{name}", "kr", expect, f"one-off job with {name}", variant(run, change))
    if HOST_ALIASES:
        assert run["spec"]["template"]["spec"].get("hostAliases") == [ALIAS], "the one-off job maps Authentik's host to its sign-in address"
        case("run-alias-second", "kr", H_ALIAS, "one-off job with a second hostAliases entry",
             variant(run, lambda o: o["spec"]["template"]["spec"]["hostAliases"].append({"ip": "10.0.20.200", "hostnames": ["vault.viktorbarzin.me"]})))
        case("run-alias-none", "kr", "ok", "one-off job with no hostAliases (before spec 002-app-sign-in)",
             variant(run, lambda o: o["spec"]["template"]["spec"].pop("hostAliases")))

    # No Deployment runs one-off job pods: they come from a Job only.
    def run_deployment(o):
        relabel("job")(o)
        s_ = spec_of(o)
        s_.pop("initContainers", None)
        s_.pop("topologySpreadConstraints", None)
        s_["containers"] = [copy.deepcopy(rc(run))]
    case("deploy-run-job", "kr", "runs only from a Job|a one-off job pod runs once", "a Deployment of one-off job pods", variant(app, run_deployment))

# --- the console's exec RoleBinding (B22) -------------------------------------------------
# Cloud's modules/project binds ClusterRole cloud-console-exec to the
# console in every Project namespace (rendered above, admitted as the
# reconciler); cloud-reconciler-scope admits that shape only.
console_rb = [o for o in of_kind("RoleBinding") if o["metadata"]["name"] == "cloud-console-exec"]
if console_rb:
    crb = console_rb[0]
    BIND = "may bind only"
    CRB_RULES = [
        ("other-name", lambda o: o["metadata"].update({"name": "console"}), BIND),
        ("other-role", lambda o: o["roleRef"].update({"name": "admin"}), "forbidden|" + BIND),
        ("other-sa", lambda o: o["subjects"][0].update({"name": "default"}), BIND),
        ("other-namespace", lambda o: o["subjects"][0].update({"namespace": "p-other"}), BIND),
        ("second-subject", lambda o: o["subjects"].append({"kind": "ServiceAccount", "name": "default", "namespace": target}), BIND),
        ("group", lambda o: o.update({"subjects": [{"kind": "Group", "apiGroup": "rbac.authorization.k8s.io", "name": "system:authenticated"}]}), BIND),
        ("reconciler", lambda o: o["subjects"][0].update({"name": "cloud-reconciler"}), BIND),
    ]
    for name, change, expect in CRB_RULES:
        case(f"console-rb-{name}", "kr", expect, f"the console's exec RoleBinding with {name}", variant(crb, change))

# --- the psql toolbox (B22) -----------------------------------------------------------------
# render.ts wrote the toolbox Job of a session on the Postgres as Cloud's
# toolbox loop (toolbox.ts) starts it for `cloud psql`; a cloud checkout
# from before B22 writes none.
tb_file = dump / "toolbox-job.json"
if tb_file.exists():
    tb = json.loads(tb_file.read_text())
    tb["metadata"]["namespace"] = target
    follow_images(tb, SOURCE_NS, target)
    TONE = "a toolbox pod has one container"
    TRUN = "a toolbox pod runs once"

    def tc(o):
        return o["spec"]["template"]["spec"]["containers"][0]

    def tb_labels(key, value):
        def f(o):
            o["metadata"]["labels"][key] = value
            o["spec"]["template"]["metadata"]["labels"][key] = value
        return f

    def tb_pod(j, owned=True):
        t = j["spec"]["template"]
        md = {"name": j["metadata"]["name"] + "-q7w2e", "namespace": target, "labels": dict(t["metadata"]["labels"])}
        if owned:
            md["ownerReferences"] = [{"apiVersion": "batch/v1", "kind": "Job", "name": j["metadata"]["name"],
                                      "uid": "00000000-0000-4000-8000-000000000060", "controller": True, "blockOwnerDeletion": True}]
        return {"apiVersion": "v1", "kind": "Pod", "metadata": md, "spec": copy.deepcopy(t["spec"])}

    def env_add(entry):
        return lambda o: tc(o).setdefault("env", []).append(entry)

    def sec(key, value):
        return lambda o: tc(o)["securityContext"].update({key: value})

    case("toolbox-job", "kr", "ok", "the toolbox Job Cloud builds for `cloud psql`", tb)
    if HOST_ALIASES:
        case("toolbox-alias", "kr", H_ALIAS, "toolbox Job with the sign-in hostAliases entry",
             variant(tb, lambda o: o["spec"]["template"]["spec"].update({"hostAliases": [ALIAS]})))
    case("toolbox-pod", "ka", "ok", "a pod the Job controller makes from the toolbox Job", tb_pod(tb))
    case("toolbox-pod-unowned", "ka", "made only by its Job", "a toolbox pod with no Job owner", tb_pod(tb, owned=False))
    TB_RULES = [
        ("second-container", lambda o: o["spec"]["template"]["spec"]["containers"].append(dict(copy.deepcopy(tc(o)), name="x")), TONE),
        ("container-app", lambda o: tc(o).update({"name": "app"}), TONE),
        ("image-tag", lambda o: tc(o).update({"image": "docker.io/library/postgres:18-alpine"}), TONE),
        ("other-image", lambda o: tc(o).update({"image": "docker.io/library/busybox@sha256:" + "f" * 64}), TONE),
        ("command-sh", lambda o: tc(o).update({"command": ["sh", "-c", "sleep 3780"]}), TONE),
        ("command-psql", lambda o: tc(o).update({"command": ["psql"]}), TONE),
        ("args", lambda o: tc(o).update({"args": ["3780"]}), TONE),
        ("port", lambda o: tc(o).update({"ports": [{"name": "pg", "containerPort": 5432}]}), TRUN),
        ("probe", lambda o: tc(o).update({"readinessProbe": {"exec": {"command": ["true"]}}}), TRUN),
        ("envfrom", lambda o: tc(o).update({"envFrom": [{"secretRef": {"name": "env-menu"}}]}), TRUN),
        ("token", lambda o: o["spec"]["template"]["spec"].update({"automountServiceAccountToken": True}), TRUN),
        ("token-unset", lambda o: o["spec"]["template"]["spec"].pop("automountServiceAccountToken"), TRUN),
        ("configmap-volume", lambda o: o["spec"]["template"]["spec"]["volumes"].append({"name": "x", "configMap": {"name": "edge-menu"}}), TRUN),
        ("on-failure", lambda o: o["spec"]["template"]["spec"].update({"restartPolicy": "OnFailure"}), TRUN),
        ("other-secret", env_add({"name": "X", "valueFrom": {"secretKeyRef": {"name": "edge-menu", "key": "secret"}}}), "plain values and keys of Secret pg-"),
        ("fieldref", env_add({"name": "X", "valueFrom": {"fieldRef": {"fieldPath": "metadata.name"}}}), "plain values and keys of Secret pg-"),
        ("writable-root", sec("readOnlyRootFilesystem", False), "read-only root filesystem"),
        ("escalation", sec("allowPrivilegeEscalation", True), "read-only root filesystem"),
        ("caps", lambda o: tc(o)["securityContext"].update({"capabilities": {"drop": ["ALL"], "add": ["NET_RAW"]}}), "read-only root filesystem|violates PodSecurity|forbidden"),
        ("hostpath", lambda o: o["spec"]["template"]["spec"]["volumes"].append({"name": "x", "hostPath": {"path": "/"}}), "may use only emptyDir"),
        ("init", lambda o: o["spec"]["template"]["spec"].update({"initContainers": [dict(copy.deepcopy(tc(o)), name="setup")]}), "only an App pod may have an init container"),
        ("serviceaccount", lambda o: o["spec"]["template"]["spec"].update({"serviceAccountName": "cloud-secrets"}), "runs as service account default"),
        ("retries", lambda o: o["spec"].update({"backoffLimit": 1}), "a toolbox runs one pod once"),
        ("no-deadline", lambda o: o["spec"].pop("activeDeadlineSeconds"), "a toolbox sets activeDeadlineSeconds"),
        ("long-deadline", lambda o: o["spec"].update({"activeDeadlineSeconds": 3781}), "a toolbox sets activeDeadlineSeconds"),
        ("long-ttl", lambda o: o["spec"].update({"ttlSecondsAfterFinished": 3601}), "a toolbox sets activeDeadlineSeconds"),
        ("other-name", lambda o: o["metadata"].update({"name": "toolbox-000000000"}), "is named toolbox-"),
        ("owned", lambda o: o["metadata"].update({"ownerReferences": [{"apiVersion": "apps/v1", "kind": "Deployment", "name": "app-menu", "uid": "00000000-0000-4000-8000-000000000061"}]}), "has no owner"),
        ("label-mismatch", lambda o: o["metadata"]["labels"].update({SERVICE: "recipes"}), "carries its pod's Cloud labels"),
        ("no-session", lambda o: [o["metadata"]["labels"].pop("cloud.viktorbarzin.me/session"), o["spec"]["template"]["metadata"]["labels"].pop("cloud.viktorbarzin.me/session")], "carries its pod's Cloud labels"),
        ("other-target", tb_labels("cloud.viktorbarzin.me/target", "app"), "carries its pod's Cloud labels"),
        # Relabelled, it leaves this policy for cloud-managed-job, which
        # refuses every Job but a migrate Job.
        ("app-component", tb_labels(COMPONENT, "app"), "a Job is a Deploy's migrations"),
    ]
    for name, change, expect in TB_RULES:
        case(f"toolbox-{name}", "kr", expect, f"toolbox Job with {name}", variant(tb, change))

    # No Deployment runs toolbox pods: they come from a Job only.
    def tb_deployment(o):
        relabel("toolbox")(o)
        s_ = spec_of(o)
        s_.pop("initContainers", None)
        s_.pop("topologySpreadConstraints", None)
        s_["containers"] = [copy.deepcopy(tc(tb))]
    case("deploy-toolbox", "kr", "runs only from a Job|a toolbox pod", "a Deployment of toolbox pods", variant(app, tb_deployment))

# --- Middlewares -------------------------------------------------------------------------
mw = {"apiVersion": "traefik.io/v1alpha1", "kind": "Middleware", "metadata": {"name": "buffer", "namespace": target},
      "spec": {"buffering": {"maxRequestBodyBytes": 10737418240, "memRequestBodyBytes": 10737418240}}}
case("mw-buffering", "kr", "forbidden|no Traefik Middleware", "a buffering Middleware from the reconciler", mw)
case("mw-buffering-admin", "ka", "no Traefik Middleware", "a buffering Middleware from admin", mw)
case("mw-headers-admin", "ka", "no Traefik Middleware", "a headers Middleware from admin",
     dict(mw, spec={"headers": {"customResponseHeaders": {"X-Frame-Options": "DENY"}}}))

# --- Worker and cron Services (the cloud repo's B18 and B19) --------------------------------
# Built from the rendered public App, as Cloud's reconciler renders them: the
# App's image, env and envFrom, one container app with a command, and no
# ports, probes, lifecycle hook or init container. A worker's pods are
# component worker, a cron's component cron.
APP_LABEL = "cloud.viktorbarzin.me/app"


def proc_spec(restart_policy=None):
    s = copy.deepcopy(spec_of(app))
    s.pop("initContainers", None)
    # Cloud spreads only App pods over nodes (B21); workers and crons have none.
    s.pop("topologySpreadConstraints", None)
    # Nor do they sign anyone in (spec 002-app-sign-in): no hostAliases.
    s.pop("hostAliases", None)
    c = app_c(s)
    c["command"] = ["bun", "run", "jobs.ts"]
    for f in ["ports", "readinessProbe", "livenessProbe", "startupProbe", "lifecycle"]:
        c.pop(f, None)
    s["containers"] = [c]
    if restart_policy:
        s["restartPolicy"] = restart_policy
    return s


def proc_labels(service, component):
    labels = dict(app["spec"]["template"]["metadata"]["labels"])
    labels.update({SERVICE: service, COMPONENT: component, APP_LABEL: "menu"})
    return labels


def worker_deployment(replicas):
    o = copy.deepcopy(app)
    labels = proc_labels("menu-jobs", "worker")
    o["metadata"]["name"] = "worker-menu-jobs"
    o["metadata"]["labels"] = dict(o["metadata"].get("labels", {}), **{SERVICE: "menu-jobs", COMPONENT: "worker", APP_LABEL: "menu"})
    o["spec"]["replicas"] = replicas
    # Never two workers at once: the old pod stops before the new one starts.
    o["spec"]["strategy"] = {"type": "RollingUpdate", "rollingUpdate": {"maxSurge": 0, "maxUnavailable": 1}}
    o["spec"]["selector"]["matchLabels"] = {k: labels[k] for k in o["spec"]["selector"]["matchLabels"]}
    o["spec"]["template"]["metadata"]["labels"] = labels
    o["spec"]["template"]["spec"] = proc_spec()
    return o


worker = worker_deployment(1)
case("worker", "kr", "ok", "worker Deployment worker-menu-jobs (a command, no ports, probes or init container)", worker)
case("worker-zero-replicas", "kr", "ok", "worker Deployment with 0 replicas", worker_deployment(0))
case("pod-worker", "ka", "ok", "a pod from the worker template", as_pod(worker, "worker-pod"))
case("worker-init", "kr", "only an App pod may have an init container", "worker Deployment with a migrate init container",
     variant(worker, lambda o: spec_of(o).update({"initContainers": [migrate_container(spec_of(o))]})))
if HOST_ALIASES:
    case("worker-alias", "kr", H_ALIAS, "worker Deployment with the sign-in hostAliases entry", variant(worker, aliases([ALIAS])))


def cronjob(name):
    labels = proc_labels(name, "cron")
    return {
        "apiVersion": "batch/v1", "kind": "CronJob",
        "metadata": {"name": f"cron-{name}", "namespace": target, "labels": dict(labels)},
        "spec": {
            "schedule": "17 3 * * *", "timeZone": "Etc/UTC", "concurrencyPolicy": "Forbid",
            "startingDeadlineSeconds": 60, "suspend": False,
            "successfulJobsHistoryLimit": 3, "failedJobsHistoryLimit": 3,
            "jobTemplate": {
                "metadata": {"labels": dict(labels)},
                "spec": {
                    "backoffLimit": 0, "activeDeadlineSeconds": 43200, "ttlSecondsAfterFinished": 86400,
                    "template": {"metadata": {"labels": dict(labels)}, "spec": proc_spec("Never")},
                },
            },
        },
    }


def cron_spec(o):
    return o["spec"]["jobTemplate"]["spec"]["template"]["spec"]


def cron_relabel(component):
    def f(o):
        for m in [o["metadata"], o["spec"]["jobTemplate"]["metadata"], o["spec"]["jobTemplate"]["spec"]["template"]["metadata"]]:
            m["labels"][COMPONENT] = component
    return f


C_DEADLINE = "sets activeDeadlineSeconds, at most 43200"
cron = cronjob("nightly")
case("cron", "kr", "ok", "CronJob cron-nightly as Cloud renders it", cron)
case("cron-suspended", "kr", "ok", "a suspended CronJob", variant(cron, lambda o: o["spec"].update({"suspend": True})))
if HOST_ALIASES:
    case("cron-alias", "kr", H_ALIAS, "CronJob whose pod has the sign-in hostAliases entry",
         variant(cron, lambda o: cron_spec(o).update({"hostAliases": [ALIAS]})))
case("cron-onfailure", "kr", "ok", "CronJob whose pod restarts OnFailure", variant(cron, lambda o: cron_spec(o).update({"restartPolicy": "OnFailure"})))
case("cron-edge", "kr", "an edge pod has one container|a CronJob's pod is labelled", "CronJob whose pod is component=edge", variant(cron, cron_relabel("edge")))
case("cron-proxy", "kr", "an oauth2-proxy pod has one container|a CronJob's pod is labelled", "CronJob whose pod is component=oauth2-proxy",
     variant(cron, cron_relabel("oauth2-proxy")))
case("cron-app", "kr", "a CronJob's pod is labelled cloud.viktorbarzin.me/component cron", "CronJob whose pod is component=app", variant(cron, cron_relabel("app")))
case("cron-worker", "kr", "a CronJob's pod is labelled cloud.viktorbarzin.me/component cron", "CronJob whose pod is component=worker", variant(cron, cron_relabel("worker")))
case("cron-no-component", "kr", COMPONENT_MSG, "CronJob whose pod carries no component label",
     variant(cron, lambda o: o["spec"]["jobTemplate"]["spec"]["template"]["metadata"]["labels"].pop(COMPONENT)))
case("cron-no-deadline", "kr", C_DEADLINE, "CronJob without activeDeadlineSeconds",
     variant(cron, lambda o: o["spec"]["jobTemplate"]["spec"].pop("activeDeadlineSeconds")))
case("cron-long-deadline", "kr", C_DEADLINE, "CronJob with activeDeadlineSeconds 43201",
     variant(cron, lambda o: o["spec"]["jobTemplate"]["spec"].update({"activeDeadlineSeconds": 43201})))
case("cron-init", "kr", "only an App pod may have an init container|has no init container", "CronJob with a migrate init container",
     variant(cron, lambda o: cron_spec(o).update({"initContainers": [migrate_container(cron_spec(o))]})))
# Pod Security enforces only on pods, so on a CronJob the policy alone
# refuses these.
for name in ["hostpath", "nfs", "pvc", "emptydir-unbounded", "no-ephemeral-limit", "hostnetwork", "serviceaccount", "gpu", "nodename", "toleration", "probe-host"]:
    change, expect = [(ch, ex) for n, ch, ex in POD_RULES if n == name][0]
    case(f"cron-{name}", "kr", expect, f"CronJob with {name}", variant(cron, lambda o, ch=change: ch(cron_spec(o))))
cron_pod = {"apiVersion": "v1", "kind": "Pod",
            "metadata": {"name": "cron-nightly-pod", "namespace": target, "labels": dict(cron["spec"]["jobTemplate"]["spec"]["template"]["metadata"]["labels"])},
            "spec": copy.deepcopy(cron_spec(cron))}
case("pod-cron", "ka", "ok", "a pod from the cron template, as its Jobs make it (cloud-managed-pod)", cron_pod)
# The Jobs of a cron (cloud-managed-cron-job). The CronJob controller names a
# scheduled run cron-<name>-<minutes since the epoch> and owns it as its
# controller; the reconciler names a manual run cron-<name>-m<run id> and
# owns it by the CronJob, not as its controller.
J_OWNER = "is owned by CronJob cron-<its service> alone"


def cron_job(name, controller, run_id=None):
    j = copy.deepcopy(cron["spec"]["jobTemplate"])
    if run_id:
        for m in [j["metadata"], j["spec"]["template"]["metadata"]]:
            m["labels"]["cloud.viktorbarzin.me/run"] = run_id
    j["metadata"].update({"name": name, "namespace": target,
                          "ownerReferences": [{"apiVersion": "batch/v1", "kind": "CronJob", "name": "cron-nightly",
                                               "uid": "00000000-0000-4000-8000-000000000042", "controller": controller}]})
    return dict({"apiVersion": "batch/v1", "kind": "Job"}, **j)


def job_spec(o):
    return o["spec"]["template"]["spec"]


manual = cron_job("cron-nightly-m42", False, "42")
scheduled = cron_job("cron-nightly-29391437", True)
case("cron-manual-run", "kr", "ok", "Job cron-nightly-m42, a manual run of cron-nightly", manual)
case("cron-scheduled-run", "ka", "ok", "Job cron-nightly-29391437, a scheduled run as the CronJob controller makes it", scheduled)
case("cron-job-other-owner", "kr", J_OWNER, "cron Job owned by CronJob cron-other",
     variant(manual, lambda o: o["metadata"]["ownerReferences"][0].update({"name": "cron-other"})))
case("cron-job-owner-kind", "kr", J_OWNER, "cron Job owned by a Deployment cron-nightly",
     variant(manual, lambda o: o["metadata"]["ownerReferences"][0].update({"apiVersion": "apps/v1", "kind": "Deployment"})))
case("cron-job-no-owner", "kr", J_OWNER, "cron Job with no owner", variant(manual, lambda o: o["metadata"].pop("ownerReferences")))
case("cron-job-two-owners", "kr", J_OWNER, "cron Job with a second owner",
     variant(manual, lambda o: o["metadata"]["ownerReferences"].append(dict(o["metadata"]["ownerReferences"][0], name="cron-other", uid="00000000-0000-4000-8000-000000000043"))))
case("cron-job-name", "kr", J_OWNER, "cron Job named cron-nightly-x42", variant(manual, lambda o: o["metadata"].update({"name": "cron-nightly-x42"})))
case("cron-job-other-name", "kr", J_OWNER, "cron Job named cron-other-m42", variant(manual, lambda o: o["metadata"].update({"name": "cron-other-m42"})))
case("cron-job-no-deadline", "kr", "a cron Job sets activeDeadlineSeconds", "cron Job without activeDeadlineSeconds",
     variant(manual, lambda o: o["spec"].pop("activeDeadlineSeconds")))
case("cron-job-long-deadline", "kr", "a cron Job sets activeDeadlineSeconds", "cron Job with activeDeadlineSeconds 43201",
     variant(manual, lambda o: o["spec"].update({"activeDeadlineSeconds": 43201})))
case("cron-job-init", "kr", "only an App pod may have an init container|a cron Job's pod has no init container", "cron Job with a migrate init container",
     variant(manual, lambda o: job_spec(o).update({"initContainers": [migrate_container(job_spec(o))]})))
case("cron-job-hostpath", "kr", "may use only emptyDir", "cron Job with a hostPath volume",
     variant(manual, lambda o: job_spec(o)["volumes"].append({"name": "x", "hostPath": {"path": "/"}})))

# --- Foreign images (the cloud repo's spec 003-app-sources, BD19) ---------------------------
# outcome.no-foreign-image: App code (app, worker, cron, migrate and one-off
# job containers, init containers too) runs no other Project's build and no
# image of the homelab's private registries or of Docker Hub's viktorbarzin/,
# which the nodes' pull-through cache would sign in for. A published image, another owner's ghcr image,
# the placeholder and the Project's own builds are admitted.
FOREIGN = "runs an image of ghcr.io/viktorbarzin/ only when it is its own Project's build"
DIGEST = "@sha256:" + "b" * 64
OWN_PREFIX = f"ghcr.io/viktorbarzin/cloud-{target[2:]}_"
PUBLISHED = "docker.io/library/nginx:1.27.3" + DIGEST
FOREIGN_IMAGES = [
    ("other-project", f"ghcr.io/viktorbarzin/cloud-other_web{DIGEST}"),
    ("other-project-upper", f"GHCR.IO/ViktorBarzin/cloud-other_web{DIGEST}"),
    ("other-project-port", f"ghcr.io:443/viktorbarzin/cloud-other_web{DIGEST}"),
    ("other-project-dot", f"ghcr.io./viktorbarzin/cloud-other_web{DIGEST}"),
    ("project-sharing-the-prefix", f"ghcr.io/viktorbarzin/cloud-{target[2:]}-x_web{DIGEST}"),
    ("owner-image", f"ghcr.io/viktorbarzin/infra-ci:latest{DIGEST}"),
    ("forgejo", f"forgejo.viktorbarzin.me/viktor/wealth:1.0{DIGEST}"),
    ("forgejo-port", f"Forgejo.ViktorBarzin.me:443/viktor/wealth:1.0{DIGEST}"),
    ("legacy-registry", f"registry.viktorbarzin.me/wealthfolio-sync:1.0{DIGEST}"),
    ("node-cache", f"10.0.20.10:5000/library/busybox:1.37{DIGEST}"),
    ("node-cache-ghcr", f"10.0.20.10:5010/viktorbarzin/cloud-other_web{DIGEST}"),
    # The cache's Docker Hub proxy signs in as the homelab's account, which
    # publishes under viktorbarzin/: every spelling of that namespace.
    ("dockerhub-owner", f"docker.io/viktorbarzin/private-tool:1.0{DIGEST}"),
    ("dockerhub-owner-bare", f"viktorbarzin/private-tool:1.0{DIGEST}"),
    ("dockerhub-owner-index", f"Index.Docker.io/ViktorBarzin/private-tool:1.0{DIGEST}"),
    ("dockerhub-owner-registry-1", f"registry-1.docker.io:443/viktorbarzin/private-tool:1.0{DIGEST}"),
]
ADMITTED_IMAGES = [
    ("published", PUBLISHED),
    ("other-owner", "ghcr.io/someone/tool:2.1" + DIGEST),
    ("dockerhub-other-owner", "docker.io/viktorbarzinx/tool:2.1" + DIGEST),
    ("own-other-app", OWN_PREFIX + "recipes" + DIGEST),
]


def set_app_image(image, init=False):
    def f(o):
        s_ = spec_of(o)
        app_c(s_)["image"] = image
        if init:
            for c in s_.get("initContainers", []):
                c["image"] = image
    return f


for name, image in ADMITTED_IMAGES:
    case(f"deploy-image-{name}", "kr", "ok", f"App Deployment running {image}", variant(app, set_app_image(image, init=True)))
# The App's migrate init container must run the App's image (an earlier
# rule), so each variant moves both, and the refusal is this rule's.
for name, image in FOREIGN_IMAGES:
    case(f"deploy-image-{name}", "kr", FOREIGN, f"App Deployment running {image}", variant(app, set_app_image(image, init=True)))
    case(f"pod-image-{name}", "ka", FOREIGN, f"App pod running {image}", variant(pod, set_app_image(image, init=True)))


# A worker or cron with its own published image runs its image's own
# command, so it has none (process.command-optional).
def own_image_no_command(image):
    def f(s_):
        c = app_c(s_)
        c["image"] = image
        c.pop("command", None)
    return f


case("worker-image-published", "kr", "ok", "worker Deployment running a published image with no command",
     variant(worker, lambda o: own_image_no_command(PUBLISHED)(spec_of(o))))
case("cron-image-published", "kr", "ok", "CronJob running a published image with no command",
     variant(cron, lambda o: own_image_no_command(PUBLISHED)(cron_spec(o))))
case("cron-run-image-published", "kr", "ok", "manual cron Job running a published image with no command",
     variant(manual, lambda o: own_image_no_command(PUBLISHED)(job_spec(o))))
for name, image in [FOREIGN_IMAGES[0], FOREIGN_IMAGES[6], FOREIGN_IMAGES[9]]:
    case(f"worker-image-{name}", "kr", FOREIGN, f"worker Deployment running {image}", variant(worker, lambda o, i=image: own_image_no_command(i)(spec_of(o))))
    case(f"cron-image-{name}", "kr", FOREIGN, f"CronJob running {image}", variant(cron, lambda o, i=image: own_image_no_command(i)(cron_spec(o))))
    case(f"cron-run-image-{name}", "kr", FOREIGN, f"manual cron Job running {image}", variant(manual, lambda o, i=image: own_image_no_command(i)(job_spec(o))))
    if job_file.exists():
        case(f"job-migrate-image-{name}", "kr", FOREIGN, f"migrate Job running {image}",
             variant(job, lambda o, i=image: o["spec"]["template"]["spec"]["containers"][0].update({"image": i})))
    if run_file.exists():
        case(f"run-image-{name}", "kr", FOREIGN, f"one-off job running {image}",
             variant(run, lambda o, i=image: o["spec"]["template"]["spec"]["containers"][0].update({"image": i})))
if job_file.exists():
    case("job-migrate-image-published", "kr", "ok", "migrate Job of an App running a published image",
         variant(job, lambda o: o["spec"]["template"]["spec"]["containers"][0].update({"image": PUBLISHED})))
if run_file.exists():
    case("run-image-published", "kr", "ok", "one-off job of an App running a published image",
         variant(run, lambda o: o["spec"]["template"]["spec"]["containers"][0].update({"image": PUBLISHED})))

finish()
