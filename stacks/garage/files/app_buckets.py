"""Buckets for apps outside Cloud (stacks/garage/main.tf, local.app_buckets).

The Job garage-app-buckets-<hash> runs this once per change to that map or
to this file. For each bucket in APP_BUCKETS, JSON
{"<bucket>": {"quota_bytes": N, "abort_incomplete_upload_days": D}}
(or the file APP_BUCKETS_FILE names):

  - the bucket, by its global alias, with that size quota and no object limit;
  - one lifecycle rule and no other: abort every multipart upload still
    unfinished D days after it began. Garage's lifecycle worker applies it
    once a day at midnight UTC. The rule is set through the admin API
    (UpdateBucket lifecycleRules), because over S3 it needs the owner bit,
    which app keys never get;
  - its key, named app:<bucket>, imported with the id and secret that
    Terraform made (env APP_KEY_ID_<NAME> and APP_KEY_SECRET_<NAME>, <NAME>
    upper-cased with dashes as underscores), with read and write on that
    bucket and never owner;
  - no other key named app:<bucket>, so the key of a replaced id loses its
    access.

Every step reads first, so a second run writes nothing. Keys named
cloud:<...> (Cloud's reconciler) and cloud-backup (the nightly backup) are
never touched. A bucket removed from the map stays in Garage; delete it by
hand (docs/runbooks/garage.md).

Garage cannot change a key's secret. A key id that already exists with
another secret stops the run: replace the id and the secret together.

Any admin API error stops the run with exit code 1. No secret is printed.
"""

import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

KEY_PREFIX = "app:"
LIFECYCLE_RULE_ID = "abort-incomplete-multipart-uploads"


class Admin:
    def __init__(self, url, token):
        self.url = url.rstrip("/")
        self.token = token.strip()

    def call(self, method, op, query=None, body=None, missing_ok=False):
        url = f"{self.url}/v2/{op}"
        if query:
            url += "?" + urllib.parse.urlencode(query)
        req = urllib.request.Request(
            url,
            data=None if body is None else json.dumps(body).encode(),
            method=method,
            headers={"Authorization": "Bearer " + self.token, "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            if missing_ok and e.code == 404:
                return None
            # Garage's error JSON names the problem and holds no secret.
            sys.exit(f"admin API {op}: HTTP {e.code}: {e.read()[:300]!r}")
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            sys.exit(f"admin API {op}: {e}")


def env_name(bucket):
    return bucket.upper().replace("-", "_")


def lifecycle_rules(abort_days):
    """The rule list as the admin API takes it and GetBucketInfo answers it."""
    return [
        {
            "ID": LIFECYCLE_RULE_ID,
            "Status": "Enabled",
            "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": abort_days},
        }
    ]


def wanted(environ):
    """[(bucket, quota bytes, abort days, key id, key secret)], or exit if any is missing."""
    try:
        if environ.get("APP_BUCKETS_FILE"):
            with open(environ["APP_BUCKETS_FILE"]) as f:
                buckets = json.load(f)
        else:
            buckets = json.loads(environ["APP_BUCKETS"])
    except (KeyError, ValueError, OSError) as e:
        sys.exit(f"APP_BUCKETS must be a JSON object: {e}")
    out = []
    for bucket in sorted(buckets):
        quota = buckets[bucket].get("quota_bytes")
        if not isinstance(quota, int) or quota <= 0:
            sys.exit(f"{bucket}: quota_bytes must be a positive integer")
        abort_days = buckets[bucket].get("abort_incomplete_upload_days")
        if not isinstance(abort_days, int) or abort_days <= 0:
            sys.exit(f"{bucket}: abort_incomplete_upload_days must be a positive integer")
        names = [f"APP_KEY_ID_{env_name(bucket)}", f"APP_KEY_SECRET_{env_name(bucket)}"]
        missing = [n for n in names if not environ.get(n, "").strip()]
        if missing:
            sys.exit(f"{bucket}: {', '.join(missing)} not set")
        out.append((bucket, quota, abort_days, environ[names[0]].strip(), environ[names[1]].strip()))
    return out


def ensure_bucket(admin, alias, quota, abort_days):
    info = admin.call("GET", "GetBucketInfo", {"globalAlias": alias}, missing_ok=True)
    if info is None:
        info = admin.call("POST", "CreateBucket", body={"globalAlias": alias})
        print(f"{alias}: created bucket {info['id']}")
    quotas = info.get("quotas") or {}
    if quotas.get("maxSize") != quota or quotas.get("maxObjects") is not None:
        # Both fields must be sent: an absent one is not "unchanged".
        admin.call("POST", "UpdateBucket", {"id": info["id"]}, {"quotas": {"maxSize": quota, "maxObjects": None}})
        print(f"{alias}: quota set to {quota} bytes")
    rules = lifecycle_rules(abort_days)
    if info.get("lifecycleRules") != rules:
        # The list replaces every rule the bucket had.
        admin.call("POST", "UpdateBucket", {"id": info["id"]}, {"lifecycleRules": rules})
        print(f"{alias}: unfinished multipart uploads abort after {abort_days} day(s)")
    return info


def ensure_key(admin, alias, key_id, secret):
    name = KEY_PREFIX + alias
    info = admin.call("GET", "GetKeyInfo", {"id": key_id, "showSecretKey": "true"}, missing_ok=True)
    if info is None:
        admin.call("POST", "ImportKey", body={"accessKeyId": key_id, "secretAccessKey": secret, "name": name})
        print(f"{alias}: imported key {key_id}")
    elif info.get("secretAccessKey") != secret:
        sys.exit(f"{alias}: key {key_id} exists with another secret; replace its id and secret together")
    for key in admin.call("GET", "ListKeys"):
        if key.get("name") == name and key["id"] != key_id:
            admin.call("POST", "DeleteKey", {"id": key["id"]})
            print(f"{alias}: deleted old key {key['id']}")


def ensure_grant(admin, alias, bucket_info, key_id):
    want = {"read": True, "write": True, "owner": False}
    have = next((k["permissions"] for k in bucket_info.get("keys", []) if k["accessKeyId"] == key_id), {})
    if all(bool(have.get(p)) == v for p, v in want.items()):
        return
    if have.get("owner"):
        admin.call(
            "POST",
            "DenyBucketKey",
            body={"bucketId": bucket_info["id"], "accessKeyId": key_id, "permissions": {"read": False, "write": False, "owner": True}},
        )
    admin.call("POST", "AllowBucketKey", body={"bucketId": bucket_info["id"], "accessKeyId": key_id, "permissions": want})
    print(f"{alias}: key {key_id} may read and write")


def main(environ):
    todo = wanted(environ)
    admin = Admin(environ["GARAGE_ADMIN_URL"], environ["GARAGE_ADMIN_TOKEN"])
    for alias, quota, abort_days, key_id, secret in todo:
        ensure_bucket(admin, alias, quota, abort_days)
        ensure_key(admin, alias, key_id, secret)
        # Read again: the grants of a key deleted above are gone.
        info = admin.call("GET", "GetBucketInfo", {"globalAlias": alias})
        ensure_grant(admin, alias, info, key_id)
    print(f"{len(todo)} app bucket(s) in place")


if __name__ == "__main__":
    main(os.environ)
