"""fleet-auth: the login check of the HA fleet backup store (stacks/ha-fleet-backups).

rclone serve webdav --auth-proxy runs this once per new login. argv[1] is
the path the rclone process serves: sites, golden or all. stdin is
{"client_ip", "pass", "user"}. On a valid login it prints an S3 backend
whose _root is the part of the bucket that login reaches, and exits 0;
otherwise it exits 1 and prints nothing.

  sites   site-<slug>-v<N>  ->  <bucket>/sites/<slug>
  golden  site-<slug>-v<N>  ->  <bucket>/golden (rclone serves it read-only)
  all     admin             ->  <bucket>

A Site's password is the lowercase hex sha256 of "<MASTER>:<slug>:<N>", so
a new Site needs no step here. REVOKED_LOGINS lists "<slug>:<N>" pairs that
are refused. rclone writes stderr to its log: never print a secret there.
"""

import hashlib
import hmac
import json
import os
import re
import sys

# The slug pattern of `homelab fleet` (infra cli/fleet.go, fleetSlugRe).
SITE_LOGIN = re.compile(r"site-([a-z0-9][a-z0-9-]{1,30})-v([1-9][0-9]{0,5})")


def same(given, expected):
    return bool(expected) and hmac.compare_digest(given.encode(), expected.encode())


def root_for(mode, user, password, env):
    bucket = env["S3_BUCKET"]
    if mode == "all":
        return bucket if user == "admin" and same(password, env.get("ADMIN_PASSWORD", "")) else None
    if mode not in ("sites", "golden"):
        return None
    m = SITE_LOGIN.fullmatch(user)
    master = env.get("MASTER", "")
    if m is None or not master:
        return None
    slug, n = m.group(1), m.group(2)
    if f"{slug}:{n}" in env.get("REVOKED_LOGINS", "").split():
        return None
    if not same(password, hashlib.sha256(f"{master}:{slug}:{n}".encode()).hexdigest()):
        return None
    return f"{bucket}/sites/{slug}" if mode == "sites" else f"{bucket}/golden"


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    try:
        login = json.load(sys.stdin)
        user, password = login["user"], login["pass"]
        if not isinstance(user, str) or not isinstance(password, str) or not password.isascii():
            raise ValueError
    except (ValueError, KeyError, TypeError):
        sys.exit(f"fleet-auth: refused a malformed login on {mode!r}")
    env = os.environ
    root = root_for(mode, user, password, env)
    if root is None:
        sys.exit(f"fleet-auth: refused {user[:64]!r} on {mode!r}")
    json.dump({
        "type": "s3",
        "provider": "Other",
        "endpoint": env["S3_ENDPOINT"],
        "region": env.get("S3_REGION", "garage"),
        "access_key_id": env["S3_ACCESS_KEY_ID"],
        "secret_access_key": env["S3_SECRET_ACCESS_KEY"],
        "force_path_style": "true",
        # The app key may read and write the bucket but does not own it.
        "no_check_bucket": "true",
        # Every Site uploads its nightly backup at 02:00, all at once. One
        # 5 MiB part in flight per upload, not rclone's four, keeps the front's
        # memory at about 10 MiB per upload; Garage is near, the Box's uplink
        # is the slow end.
        "chunk_size": "5Mi",
        "upload_concurrency": "1",
        "_root": root,
    }, sys.stdout)


if __name__ == "__main__":
    main()
