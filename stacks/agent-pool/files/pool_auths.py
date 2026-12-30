"""Back up and restore the Pool's stored sign-ins (spec 003: sub.backup).

  pool_auths.py backup         Loop task auths-backup (hourly, in the Pool's pod):
                               download every on-disk credential through
                               the management API and write them, as one bundle,
                               to Vault secret/agent-pool-auths#auths_json_b64.
  pool_auths.py restore DIR    init container: when DIR holds no *.json, fill it
                               from the bundle ESO mounted at /restore.

The bundle is base64 of a JSON map {file name: file content}: Kubernetes secret
keys cannot hold the '@' in CLIProxyAPI's file names. A backup with no files
never overwrites the last good one, and a restore never touches a volume that
already holds sign-ins.

The backup runs beside the Pool in its pod, and can start while the Pool
container is still starting or restarting. backup() first waits up to
POOL_WAIT_SECONDS (default 300) for the management API to accept connections;
an HTTP error (a wrong key, say) still fails at once.
"""

import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def files_to_back_up(listing):
    return [
        f["name"] for f in listing.get("files", [])
        if f.get("source") == "file" and not f.get("runtime_only") and f.get("name", "").endswith(".json")
    ]


def bundle(files):
    return base64.b64encode(json.dumps(files, sort_keys=True).encode()).decode()


def unbundle(text):
    if not text or text.strip() in ("none", ""):
        return {}
    return json.loads(base64.b64decode(text))


def restore(directory, text):
    os.makedirs(directory, exist_ok=True)
    if any(n.endswith(".json") for n in os.listdir(directory)):
        return 0
    written = 0
    for name, content in unbundle(text).items():
        if os.path.basename(name) != name or not name.endswith(".json"):
            continue
        path = os.path.join(directory, name)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(content)
        written += 1
    return written


def _get(url, key):
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {key}"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read().decode()


def _post_json(url, body, headers=None):
    req = urllib.request.Request(
        url, data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", **(headers or {})}, method="POST",
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read() or b"{}")


def _get_when_up(url, key, wait, sleep=time.sleep, clock=time.monotonic):
    """_get, retrying connection errors (the Pool restarting) for up to wait seconds."""
    deadline = clock() + wait
    while True:
        try:
            return _get(url, key)
        except urllib.error.HTTPError:
            raise
        except (urllib.error.URLError, ConnectionError, TimeoutError) as e:
            if clock() >= deadline:
                raise
            print(f"pool not reachable ({e}); retrying in 10s", flush=True)
            sleep(10)


def backup():
    pool = os.environ["POOL_URL"]
    key = os.environ["MANAGEMENT_KEY"]
    vault = os.environ["VAULT_ADDR"]
    wait = int(os.environ.get("POOL_WAIT_SECONDS", "300"))
    listing = json.loads(_get_when_up(f"{pool}/v8/management/credentials", key, wait))
    names = files_to_back_up(listing)
    if not names:
        print("no stored sign-ins; keeping the last backup")
        return
    files = {
        n: _get(f"{pool}/v8/management/credentials/download?name={urllib.parse.quote(n)}", key)
        for n in names
    }
    with open("/var/run/secrets/kubernetes.io/serviceaccount/token") as f:
        jwt = f.read()
    token = _post_json(f"{vault}/v1/auth/kubernetes/login", {"role": "agent-pool-backup", "jwt": jwt})["auth"]["client_token"]
    _post_json(f"{vault}/v1/secret/data/agent-pool-auths", {"data": {"auths_json_b64": bundle(files)}},
               {"X-Vault-Token": token})
    print(f"backed up {len(files)} sign-ins: {', '.join(sorted(files))}")


def main(argv):
    if argv[1:2] == ["backup"]:
        backup()
    elif argv[1:2] == ["restore"] and len(argv) == 3:
        src = "/restore/auths_json_b64"
        text = open(src).read() if os.path.exists(src) else ""
        print(f"restored {restore(argv[2], text)} sign-ins into {argv[2]}")
    else:
        sys.exit("usage: pool_auths.py backup | restore DIR")


if __name__ == "__main__":
    main(sys.argv)
