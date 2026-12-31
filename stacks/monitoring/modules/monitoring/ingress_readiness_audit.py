#!/usr/bin/env python3
"""Name the ingress-backed workloads that have no HTTP readiness probe.

Per-app health is each pod's readiness probe (PodStuckNotReady). That only
works when the probe asks the app over HTTP: a TCP probe passes while the app
answers 500, and no probe at all marks the pod Ready the moment it starts.
This audit finds every Deployment or StatefulSet that a Traefik route sends
traffic to and that has no container with readinessProbe.httpGet.

Route -> Service -> workload: Ingress paths and IngressRoute services name a
Service; a workload backs it when its pod template labels contain the
Service's selector, the same match Kubernetes uses for endpoints. Services
without a selector (manual endpoints, ExternalName) back no workload here;
job external-backends probes those.

A workload is left out when it, or the Service in front of it, carries the
annotation monitoring.viktorbarzin.me/no-http-readiness: "<reason>", and so
are Cloud's p-* namespaces. SKIP lists objects an operator writes, where no
stack can set the annotation.

Pure stdlib on purpose (no pip/apk at runtime, docs/agents/monitoring.md).
"""

import json
import os
import ssl
import sys
import urllib.request
from datetime import datetime, timezone

ANNOTATION = "monitoring.viktorbarzin.me/no-http-readiness"

# (namespace, workload name) -> reason, for workloads an operator creates.
SKIP = {
    ("calico-system", "whisker"): "made by tigera-operator; Calico's flow log UI",
    ("authentik", "ak-outpost-public"): "made by the Authentik outpost controller",
}

SA = "/var/run/secrets/kubernetes.io/serviceaccount"


def route_backends(ingresses, ingressroutes):
    """Return the set of (namespace, service) that Traefik routes to."""
    out = set()
    for ing in ingresses:
        ns = ing["metadata"]["namespace"]
        spec = ing.get("spec") or {}
        default = ((spec.get("defaultBackend") or {}).get("service") or {}).get("name")
        if default:
            out.add((ns, default))
        for rule in spec.get("rules") or []:
            for path in ((rule.get("http") or {}).get("paths")) or []:
                name = ((path.get("backend") or {}).get("service") or {}).get("name")
                if name:
                    out.add((ns, name))
    for ir in ingressroutes:
        ns = ir["metadata"]["namespace"]
        for route in (ir.get("spec") or {}).get("routes") or []:
            for svc in route.get("services") or []:
                if svc.get("kind", "Service") != "Service" or "@" in svc.get("name", ""):
                    continue
                out.add((svc.get("namespace") or ns, svc["name"]))
    return out


def _annotated(obj):
    return ANNOTATION in ((obj.get("metadata") or {}).get("annotations") or {})


def _has_http_readiness(workload):
    containers = workload["spec"]["template"]["spec"].get("containers") or []
    return any((c.get("readinessProbe") or {}).get("httpGet") for c in containers)


def find_missing(backends, services, workloads):
    """Return sorted [(namespace, kind, name)] of ingress-backed workloads
    with no HTTP readiness probe and no exemption."""
    svc_by_key = {
        (s["metadata"]["namespace"], s["metadata"]["name"]): s for s in services
    }
    missing = set()
    for key in backends:
        ns, _ = key
        svc = svc_by_key.get(key)
        if svc is None or ns.startswith("p-") or _annotated(svc):
            continue
        selector = (svc.get("spec") or {}).get("selector")
        if not selector:
            continue
        for w in workloads:
            meta = w["metadata"]
            if meta["namespace"] != ns:
                continue
            labels = ((w["spec"]["template"].get("metadata") or {}).get("labels")) or {}
            if any(labels.get(k) != v for k, v in selector.items()):
                continue
            if (ns, meta["name"]) in SKIP or _annotated(w) or _has_http_readiness(w):
                continue
            missing.add((ns, w["kind"], meta["name"]))
    return sorted(missing)


def _api(path):
    token = open(f"{SA}/token").read().strip()
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    req = urllib.request.Request(
        f"https://{host}:{port}{path}",
        headers={"Authorization": f"Bearer {token}"},
    )
    with urllib.request.urlopen(req, context=ctx, timeout=60) as resp:
        return json.load(resp)


def _items(api, path, kind=None):
    items = api(path).get("items", [])
    if kind:
        for i in items:
            i["kind"] = kind
    return items


def collect(api=_api):
    backends = route_backends(
        _items(api, "/apis/networking.k8s.io/v1/ingresses"),
        _items(api, "/apis/traefik.io/v1alpha1/ingressroutes"),
    )
    services = _items(api, "/api/v1/services")
    workloads = _items(api, "/apis/apps/v1/deployments", "Deployment") + _items(
        api, "/apis/apps/v1/statefulsets", "StatefulSet"
    )
    return find_missing(backends, services, workloads)


def push(missing, pushgateway):
    lines = [
        "# HELP ingress_backend_without_http_readiness Ingress-backed workload with no HTTP readiness probe.",
        "# TYPE ingress_backend_without_http_readiness gauge",
    ]
    for ns, kind, name in missing:
        lines.append(
            'ingress_backend_without_http_readiness{namespace="%s",kind="%s",workload="%s"} 1'
            % (ns, kind, name)
        )
    lines += [
        "# HELP ingress_readiness_audit_last_run_timestamp Unix time of the last audit run.",
        "# TYPE ingress_readiness_audit_last_run_timestamp gauge",
        "ingress_readiness_audit_last_run_timestamp %d"
        % int(datetime.now(timezone.utc).timestamp()),
    ]
    body = ("\n".join(lines) + "\n").encode()
    req = urllib.request.Request(
        f"{pushgateway}/metrics/job/ingress-readiness-audit", data=body, method="PUT"
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.status


def main():
    pushgateway = os.environ.get(
        "PUSHGATEWAY_URL",
        "http://prometheus-prometheus-pushgateway.monitoring:9091",
    )
    missing = collect()
    print(f"{len(missing)} ingress-backed workload(s) without an HTTP readiness probe")
    for ns, kind, name in missing:
        print(f"  {ns} {kind}/{name}")
    # A push failure must not read as "nothing wrong": exit non-zero so
    # LoopTaskFailing sees it instead of a stale gauge.
    status = push(missing, pushgateway)
    if status >= 300:
        print(f"pushgateway returned {status}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
