"""The HA fleet backup store (stacks/ha-fleet-backups), against the real images in docker.

Run by tests/ha-fleet-backups.test.sh. Starts the pinned Garage with an app
bucket and a read-write key that does not own it, as stacks/garage makes
it, then the store's three WebDAV fronts the way the pod runs them: the
python image with the rclone binary copied out of the rclone image, the
stack's files/serve.sh and files/fleet_auth.py. Each test talks to them the
way a Box, the worker or `homelab fleet golden save` does. Needs docker and
python3 (stdlib only).
"""

import hashlib
import http.client
import threading
import json
import os
import re
import secrets
import shutil
import subprocess
import tempfile
import time
import unittest
import urllib.parse
import xml.etree.ElementTree as ET
from base64 import b64encode

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
STACK = os.path.join(REPO, "stacks", "ha-fleet-backups")
GARAGE_STACK = os.path.join(REPO, "stacks", "garage")


def tf_local(path, name):
    m = re.search(r'^\s*%s\s*=\s*"([^"]+)"' % name, open(path).read(), re.M)
    assert m, f"local {name} not found in {path}"
    return m.group(1)


def tf_front_memory(path):
    """local.front_memory_mib: {front: MiB}, the memory limit of each front's container."""
    m = re.search(r'^\s*front_memory_mib\s*=\s*\{([^}]*)\}', open(path).read(), re.M)
    assert m, f"local front_memory_mib not found in {path}"
    return {k: int(v) for k, v in re.findall(r'(\w+)\s*=\s*(\d+)', m.group(1))}


GARAGE_IMAGE = tf_local(os.path.join(GARAGE_STACK, "main.tf"), "garage_image")
RCLONE_IMAGE = tf_local(os.path.join(STACK, "main.tf"), "rclone_image")
PYTHON_IMAGE = tf_local(os.path.join(STACK, "main.tf"), "python_image")
FRONT_MEMORY_MIB = tf_front_memory(os.path.join(STACK, "main.tf"))
SUFFIX = secrets.token_hex(4)
NET = f"hafb-test-{SUFFIX}"
GARAGE = f"hafb-test-garage-{SUFFIX}"
FRONTS = {"sites": 8080, "golden": 8081, "all": 8082}
UID = f"{os.getuid()}:{os.getgid()}"
BUCKET = "ha-fleet-backups"
MASTER = secrets.token_hex(32)
ADMIN = secrets.token_hex(16)
DAV = "{DAV:}"


def docker(*args, check=True):
    r = subprocess.run(["docker", *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        raise AssertionError(f"docker {' '.join(args[:3])}... failed: {r.stderr[-2000:]}")
    return r


def host_port(container, port):
    out = docker("port", container, str(port)).stdout.strip().splitlines()[0]
    return int(out.rsplit(":", 1)[1])


def site_login(slug, n=1):
    return f"site-{slug}-v{n}", hashlib.sha256(f"{MASTER}:{slug}:{n}".encode()).hexdigest()


ADMIN_LOGIN = ("admin", ADMIN)
# A pre-Reset backup's file names, as Home Assistant's webdav agent makes them
# (suggested_filename: spaces become "_"; the name holds the UTC time).
PRE_RESET = "Pre-Reset_2026-12-12T10:00:00+00:00_2026-12-12_10.00_00123456"


class Store(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="hafb-test-")
        for d in ("meta", "data", "bin"):
            os.makedirs(os.path.join(cls.tmp, d))
        cls.admin_token = secrets.token_urlsafe(32)
        garage_env = cls.secret_file("garage.env", {
            "GARAGE_RPC_SECRET": secrets.token_hex(32), "GARAGE_ADMIN_TOKEN": cls.admin_token, "NO_COLOR": "1",
        })
        docker("network", "create", NET)
        docker(
            "run", "-d", "--name", GARAGE, "--network", NET, "--user", UID, "-p", "127.0.0.1::3903",
            "--env-file", garage_env,
            "-v", f"{GARAGE_STACK}/files/garage.toml:/etc/garage.toml:ro",
            "-v", f"{cls.tmp}/meta:/var/lib/garage/meta", "-v", f"{cls.tmp}/data:/var/lib/garage/data",
            GARAGE_IMAGE, "/garage", "server", "--single-node",
        )
        cls.wait_garage()
        # The bucket and key as stacks/garage's Job makes them: read and
        # write, not owner.
        cls.bucket_id = cls.api("POST", "/v2/CreateBucket", {"globalAlias": BUCKET})["id"]
        key = cls.api("POST", "/v2/CreateKey", {"name": f"app:{BUCKET}"})
        cls.api("POST", "/v2/AllowBucketKey", {
            "bucketId": cls.bucket_id, "accessKeyId": key["accessKeyId"],
            "permissions": {"read": True, "write": True, "owner": False},
        })
        # The pod's init container: copy rclone out of its image.
        docker("run", "--rm", "--user", UID, "-v", f"{cls.tmp}/bin:/opt/rclone", "--entrypoint", "/bin/sh",
               RCLONE_IMAGE, "-c", "cp /usr/local/bin/rclone /opt/rclone/")
        store_env = cls.secret_file("store.env", {
            "HOME": "/tmp", "MASTER": MASTER, "ADMIN_PASSWORD": ADMIN,
            "S3_ENDPOINT": f"http://{GARAGE}:3900", "S3_REGION": "garage", "S3_BUCKET": BUCKET,
            "S3_ACCESS_KEY_ID": key["accessKeyId"], "S3_SECRET_ACCESS_KEY": key["secretAccessKey"],
            "REVOKED_LOGINS": "sim3:1",
        })
        cls.ports = {}
        # Each front gets the pod's memory limit and GOMEMLIMIT (main.tf:
        # 80% of the limit).
        for mode, port in FRONTS.items():
            name = f"hafb-test-{mode}-{SUFFIX}"
            mib = FRONT_MEMORY_MIB[mode]
            docker(
                "run", "-d", "--name", name, "--network", NET, "--user", UID, "-p", f"127.0.0.1::{port}",
                "--memory", f"{mib}m", "--memory-swap", f"{mib}m",
                "--env-file", store_env, "-e", f"GOMEMLIMIT={mib * 8 // 10}MiB",
                "-v", f"{STACK}/files:/scripts:ro", "-v", f"{cls.tmp}/bin:/opt/rclone:ro",
                PYTHON_IMAGE, "/bin/sh", "/scripts/serve.sh", mode, str(port),
            )
            cls.ports[mode] = host_port(name, port)
        cls.wait_fronts()

    @classmethod
    def tearDownClass(cls):
        docker("rm", "-f", GARAGE, *[f"hafb-test-{m}-{SUFFIX}" for m in FRONTS], check=False)
        docker("network", "rm", NET, check=False)
        shutil.rmtree(cls.tmp, ignore_errors=True)

    @classmethod
    def secret_file(cls, name, values):
        path = os.path.join(cls.tmp, name)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.writelines(f"{k}={v}\n" for k, v in values.items())
        return path

    @classmethod
    def api(cls, method, path, body=None):
        conn = http.client.HTTPConnection("127.0.0.1", cls.admin_port, timeout=10)
        conn.request(method, path, body=None if body is None else json.dumps(body),
                     headers={"Authorization": "Bearer " + cls.admin_token, "Content-Type": "application/json"})
        r = conn.getresponse()
        data = r.read()
        conn.close()
        assert r.status == 200, f"{method} {path}: {r.status} {data[:500]!r}"
        return json.loads(data or b"null")

    @classmethod
    def wait_garage(cls):
        deadline = time.time() + 60
        while time.time() < deadline:
            try:
                cls.admin_port = host_port(GARAGE, 3903)
                conn = http.client.HTTPConnection("127.0.0.1", cls.admin_port, timeout=2)
                conn.request("GET", "/health")
                status = conn.getresponse().status
                conn.close()
                if status == 200:
                    return
            except (OSError, IndexError, AssertionError, http.client.HTTPException):
                pass
            time.sleep(1)
        raise AssertionError("garage never became healthy: " + docker("logs", GARAGE, check=False).stderr[-2000:])

    @classmethod
    def wait_fronts(cls):
        deadline = time.time() + 60
        for mode in FRONTS:
            while True:
                try:
                    if cls.dav(mode, "PROPFIND", "/")[0] == 401:
                        break
                except OSError:
                    pass
                if time.time() > deadline:
                    logs = docker("logs", f"hafb-test-{mode}-{SUFFIX}", check=False)
                    raise AssertionError(f"front {mode} never answered: {logs.stderr[-2000:]}")
                time.sleep(0.5)

    @classmethod
    def dav(cls, mode, method, path, login=None, body=None, depth="1"):
        """One request to the front of `mode`; path is below /<mode>, sent as written."""
        headers = {}
        if login:
            headers["Authorization"] = "Basic " + b64encode(f"{login[0]}:{login[1]}".encode()).decode()
        if method == "PROPFIND":
            headers["Depth"] = depth
        conn = http.client.HTTPConnection("127.0.0.1", cls.ports[mode], timeout=60)
        conn.request(method, f"/{mode}{path}", body=body, headers=headers)
        r = conn.getresponse()
        out = r.status, r.read()
        conn.close()
        return out

    def listing(self, mode, path, login):
        """PROPFIND Depth 1: {href: size or None} of the entries below path."""
        status, body = self.dav(mode, "PROPFIND", path, login)
        self.assertEqual(status, 207, body[:500])
        out = {}
        for resp in ET.fromstring(body).iter(f"{DAV}response"):
            href = resp.find(f"{DAV}href").text
            size = resp.find(f".//{DAV}getcontentlength")
            out[href] = int(size.text) if size is not None and size.text else None
        here = f"/{mode}{path}"
        return {h: s for h, s in out.items() if urllib.parse.unquote(h).rstrip("/") != here.rstrip("/")}

    def put(self, mode, path, login, body):
        status, text = self.dav(mode, "PUT", urllib.parse.quote(path), login, body=body)
        return status

    def eventually(self, check, seconds=15):
        deadline = time.time() + seconds
        while True:
            try:
                return check()
            except AssertionError:
                if time.time() > deadline:
                    raise
                time.sleep(0.5)

    # ── tests (unittest runs them in name order) ──

    # backup.own-login: a new Site needs no step in the store. Home Assistant's
    # webdav config flow refuses a root that does not answer PROPFIND.
    def test_1_new_site_root_answers_207(self):
        self.assertEqual(self.listing("sites", "/", site_login("sim1")), {})

    # backup.own-folder: a Site writes only its own folder and lists only it;
    # the worker sees it under /all/sites/<slug>/. Hrefs are percent-encoded,
    # except ':', which a path may hold as it is.
    def test_2_site_writes_own_folder(self):
        sim1, sim2 = site_login("sim1"), site_login("sim2")
        tar = b"x" * 3000
        meta = json.dumps({"name": "Pre-Reset 2026-12-12T10:00:00+00:00", "extra_metadata": {"with_automatic_settings": False}}).encode()
        self.assertEqual(self.put("sites", f"/{PRE_RESET}.tar", sim1, tar), 201)
        self.assertEqual(self.put("sites", f"/{PRE_RESET}.metadata.json", sim1, meta), 201)
        self.assertEqual(self.put("sites", "/sim2-only.tar", sim2, b"y" * 10), 201)

        own = self.listing("sites", "/", sim1)
        self.assertEqual({urllib.parse.unquote(h) for h in own},
                         {f"/sites/{PRE_RESET}.tar", f"/sites/{PRE_RESET}.metadata.json"})
        self.assertEqual({urllib.parse.unquote(h) for h in self.listing("sites", "/", sim2)}, {"/sites/sim2-only.tar"})
        self.assertEqual(self.dav("sites", "GET", urllib.parse.quote(f"/{PRE_RESET}.metadata.json"), sim1), (200, meta))
        self.assertEqual(self.dav("sites", "GET", "/sim2-only.tar", sim1)[0], 404)

        everything = self.listing("all", "/sites/sim1/", ADMIN_LOGIN)
        for href in everything:
            self.assertTrue(href.startswith("/all/sites/sim1/"), href)
        sizes = {urllib.parse.unquote(h): s for h, s in everything.items()}
        self.assertEqual(sizes[f"/all/sites/sim1/{PRE_RESET}.tar"], 3000)
        self.assertEqual({urllib.parse.unquote(h) for h in self.listing("all", "/sites/", ADMIN_LOGIN)},
                         {"/all/sites/sim1/", "/all/sites/sim2/"})

    # backup.own-login: only the Site's own login gets in; a revoked one is
    # refused while the next version and the other Sites keep working.
    def test_3_logins(self):
        sim1_user, sim1_pass = site_login("sim1")
        for mode in FRONTS:
            self.assertEqual(self.dav(mode, "PROPFIND", "/")[0], 401, mode)
        self.assertEqual(self.dav("sites", "PROPFIND", "/", (sim1_user, site_login("sim2")[1]))[0], 401)
        self.assertEqual(self.dav("sites", "PROPFIND", "/", ADMIN_LOGIN)[0], 401)
        self.assertEqual(self.dav("all", "PROPFIND", "/", site_login("sim1"))[0], 401)
        self.assertEqual(self.dav("sites", "PROPFIND", "/", site_login("sim3", 1))[0], 401)
        self.assertEqual(self.dav("sites", "PROPFIND", "/", site_login("sim3", 2))[0], 207)
        self.assertEqual(self.dav("sites", "PROPFIND", "/", site_login("sim1"))[0], 207)

    # backup.own-folder: a path that climbs out of the Site's folder is refused.
    def test_4_no_way_out(self):
        sim1 = site_login("sim1")
        for path in ("/../sim2/sim2-only.tar", "/%2e%2e/sim2/sim2-only.tar", "/..%2fsim2/sim2-only.tar"):
            status, body = self.dav("sites", "GET", path, sim1)
            self.assertIn(status, (400, 404), path)
            self.assertNotEqual(body, b"y" * 10, path)

    # golden.private: the admin writes golden/ through /all/; any Site login
    # reads it on /golden/ and cannot change it; nobody else reads it.
    def test_5_golden(self):
        sim1 = site_login("sim1")
        tar, current = b"g" * 2000, json.dumps({"sha256": "ab" * 32}).encode()
        # A PUT under a missing folder is refused, so golden save makes it first.
        self.assertEqual(self.put("all", "/golden/x.tar", ADMIN_LOGIN, b"z"), 409)
        self.assertEqual(self.dav("all", "MKCOL", "/golden/", ADMIN_LOGIN)[0], 201)
        self.assertEqual(self.put("all", f"/golden/{'ab' * 32}.tar", ADMIN_LOGIN, tar), 201)
        self.assertEqual(self.put("all", "/golden/current.json", ADMIN_LOGIN, current), 201)

        def readable():
            self.assertEqual(self.dav("golden", "GET", "/current.json", sim1), (200, current))
        self.eventually(readable)
        self.assertEqual(self.dav("golden", "GET", f"/{'ab' * 32}.tar", site_login("sim2")), (200, tar))
        self.assertEqual(self.dav("golden", "GET", "/current.json")[0], 401)
        self.assertEqual(self.dav("golden", "GET", "/current.json", ADMIN_LOGIN)[0], 401)
        self.assertEqual(self.dav("golden", "GET", "/current.json", site_login("sim3", 1))[0], 401)
        for method, path in (("PUT", "/current.json"), ("PUT", "/new.tar"), ("DELETE", "/current.json"), ("MKCOL", "/x/")):
            status = self.dav("golden", method, path, sim1, body=b"evil" if method == "PUT" else None)[0]
            self.assertIn(status, (403, 404, 405), f"{method} {path}")
        self.assertEqual(self.dav("golden", "GET", "/current.json", sim1), (200, current))

    # The worker reads each folder with PROPFIND; a folder that does not exist
    # answers 404, not an error.
    def test_6_missing_folder_is_404(self):
        self.assertEqual(self.dav("all", "PROPFIND", "/nothing/", ADMIN_LOGIN)[0], 404)

    # The worker prunes: DELETE through /all/ removes both files of a backup.
    def test_7_admin_deletes(self):
        sim1 = site_login("sim1")
        for suffix in (".tar", ".metadata.json"):
            self.assertEqual(self.dav("all", "DELETE", urllib.parse.quote(f"/sites/sim1/{PRE_RESET}{suffix}"), ADMIN_LOGIN)[0], 204)

        def gone():
            self.assertEqual(self.listing("sites", "/", sim1), {})
        self.eventually(gone)

    # backup.nightly-full: every Site uploads its nightly backup at 02:00 site
    # time, all at once, and a Box's uplink is slow, so the uploads overlap.
    # 24 Sites stream at once into the sites front, within its memory limit.
    def test_7b_nightly_uploads_at_once(self):
        size, rate = 24 * 1024 * 1024, 2 * 1024 * 1024
        part = b"n" * (256 * 1024)
        results = {}

        # Home Assistant's names differ per Site (the time to the microsecond).
        # They must: rclone keeps one lock per path for all logins, so two
        # Sites writing the same name at once get 423 Locked.
        def name(slug):
            return f"Automatic_backup_2026.12.2_2026-12-12_02.00_{slug}.tar"

        def body():
            sent, start = 0, time.time()
            while sent < size:
                yield part
                sent += len(part)
                ahead = sent / rate - (time.time() - start)
                if ahead > 0:
                    time.sleep(ahead)

        def upload(slug):
            user, password = site_login(slug)
            try:
                conn = http.client.HTTPConnection("127.0.0.1", self.ports["sites"], timeout=300)
                conn.request("PUT", f"/sites/{name(slug)}", body=body(), headers={
                    "Authorization": "Basic " + b64encode(f"{user}:{password}".encode()).decode(),
                    "Content-Length": str(size),
                })
                r = conn.getresponse()
                r.read()
                conn.close()
                results[slug] = r.status
            except OSError as e:
                results[slug] = repr(e)

        slugs = [f"night{i}" for i in range(1, 25)]
        threads = [threading.Thread(target=upload, args=(slug,)) for slug in slugs]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        front = f"hafb-test-sites-{SUFFIX}"
        self.assertEqual(docker("inspect", "-f", "{{.State.Status}}", front).stdout.strip(), "running")
        events = docker("exec", front, "cat", "/sys/fs/cgroup/memory.events").stdout
        self.assertIn("oom_kill 0\n", events, "the sites front ran out of memory")
        self.assertEqual(results, {slug: 201 for slug in slugs})
        for slug in slugs:
            self.assertEqual(self.listing("sites", "/", site_login(slug)), {f"/sites/{name(slug)}": size})

    # backup.quota: a write past the bucket's quota fails and leaves no file.
    def test_8_quota(self):
        sim1 = site_login("sim1")
        self.assertEqual(self.put("sites", "/small.tar", sim1, b"s" * 1000), 201)
        info = self.api("GET", f"/v2/GetBucketInfo?id={self.bucket_id}")
        self.api("POST", f"/v2/UpdateBucket?id={self.bucket_id}",
                 {"quotas": {"maxSize": info["bytes"] + 1500, "maxObjects": None}})
        status = self.put("sites", "/big.tar", sim1, b"b" * 4000)
        self.assertEqual(status, 405)
        self.assertNotIn("/sites/big.tar", {urllib.parse.unquote(h) for h in self.listing("sites", "/", sim1)})


if __name__ == "__main__":
    unittest.main(verbosity=2)
