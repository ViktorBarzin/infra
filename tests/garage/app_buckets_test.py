"""stacks/garage/files/app_buckets.py against a fake Garage admin API (v2).

Run by tests/garage.test.sh, or alone: python3 -I tests/garage/app_buckets_test.py
garage_test.py runs the same script against the real Garage image.
"""

import importlib.util
import io
import json
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

SCRIPT = Path(__file__).resolve().parents[2] / "stacks" / "garage" / "files" / "app_buckets.py"
_spec = importlib.util.spec_from_file_location("app_buckets", SCRIPT)
ab = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ab)

TOKEN = "admin-token"
KEY_ID = "GK" + "ab" * 12
SECRET = "cd" * 32
QUOTA = 50 * 1024**3
# What GetBucketInfo answers for the lifecycle rule the script sets
# (checked against the real Garage in garage_test.py test_8_app_bucket).
RULES_1D = [{"ID": "abort-incomplete-multipart-uploads", "Status": "Enabled", "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1}}]


class FakeGarage:
    """The admin API calls app_buckets.py makes, with Garage's answers."""

    def __init__(self):
        self.buckets = {}  # id -> {"alias", "maxSize", "maxObjects", "lifecycleRules"}
        self.keys = {}  # id -> {"name", "secret"}
        self.grants = {}  # (bucket id, key id) -> permissions
        self.writes = []  # (op, body) of every POST
        self.fail = None  # op -> status, to answer an error

    def bucket_info(self, bucket_id):
        b = self.buckets[bucket_id]
        return {
            "id": bucket_id,
            "globalAliases": [b["alias"]],
            "keys": [
                {"accessKeyId": k, "name": self.keys[k]["name"], "permissions": p, "bucketLocalAliases": []}
                for (bid, k), p in self.grants.items()
                if bid == bucket_id
            ],
            "quotas": {"maxSize": b["maxSize"], "maxObjects": b["maxObjects"]},
            "lifecycleRules": b["lifecycleRules"],
        }

    def key_info(self, key_id, show_secret):
        k = self.keys[key_id]
        return {
            "accessKeyId": key_id,
            "name": k["name"],
            "secretAccessKey": k["secret"] if show_secret else None,
            "buckets": [],
            "permissions": {"createBucket": False},
            "expired": False,
        }

    def handle(self, method, op, query, body):
        if self.fail and op in self.fail:
            return self.fail[op], {"code": "InternalError", "message": "boom"}
        if method == "POST":
            self.writes.append((op, body))
        if op == "GetBucketInfo":
            for bid, b in self.buckets.items():
                if b["alias"] == query["globalAlias"]:
                    return 200, self.bucket_info(bid)
            return 404, {"code": "NoSuchBucket", "message": "Bucket not found"}
        if op == "CreateBucket":
            bid = "b%d" % (len(self.buckets) + 1)
            self.buckets[bid] = {"alias": body["globalAlias"], "maxSize": None, "maxObjects": None, "lifecycleRules": None}
            return 200, self.bucket_info(bid)
        if op == "UpdateBucket":
            # An absent field leaves that setting as it is; an empty rule list
            # removes the lifecycle configuration (Garage's UpdateBucket).
            b = self.buckets[query["id"]]
            if body.get("quotas") is not None:
                b["maxSize"] = body["quotas"]["maxSize"]
                b["maxObjects"] = body["quotas"]["maxObjects"]
            if body.get("lifecycleRules") is not None:
                b["lifecycleRules"] = body["lifecycleRules"] or None
            return 200, self.bucket_info(query["id"])
        if op == "ListKeys":
            return 200, [{"id": k, "name": v["name"], "created": None, "expired": False} for k, v in self.keys.items()]
        if op == "GetKeyInfo":
            if query["id"] not in self.keys:
                return 404, {"code": "NoSuchAccessKey", "message": "Access key not found"}
            return 200, self.key_info(query["id"], query.get("showSecretKey") == "true")
        if op == "ImportKey":
            if body["accessKeyId"] in self.keys:
                return 409, {"code": "KeyAlreadyExists", "message": "exists"}
            self.keys[body["accessKeyId"]] = {"name": body["name"], "secret": body["secretAccessKey"]}
            return 200, self.key_info(body["accessKeyId"], True)
        if op == "AllowBucketKey":
            self.grants[(body["bucketId"], body["accessKeyId"])] = dict(body["permissions"])
            return 200, self.bucket_info(body["bucketId"])
        if op == "DenyBucketKey":
            grant = self.grants.setdefault((body["bucketId"], body["accessKeyId"]), {})
            for perm, deny in body["permissions"].items():
                if deny:
                    grant[perm] = False
            return 200, self.bucket_info(body["bucketId"])
        if op == "DeleteKey":
            del self.keys[query["id"]]
            self.grants = {g: p for g, p in self.grants.items() if g[1] != query["id"]}
            return 200, None
        return 400, {"code": "InvalidRequest", "message": "unknown op " + op}


def serve(fake):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _answer(self, method):
            if self.headers.get("Authorization") != "Bearer " + TOKEN:
                status, body = 403, {"code": "AccessDenied", "message": "bad token"}
            else:
                url = urlparse(self.path)
                query = {k: v[0] for k, v in parse_qs(url.query).items()}
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length)) if length else None
                status, body = fake.handle(method, url.path.removeprefix("/v2/"), query, body)
            data = b"" if body is None else json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self._answer("GET")

        def do_POST(self):
            self._answer("POST")

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def env(url, quota=QUOTA, key_id=KEY_ID, secret=SECRET, abort_days=1):
    return {
        "GARAGE_ADMIN_URL": url,
        "GARAGE_ADMIN_TOKEN": TOKEN + "\n",
        "APP_BUCKETS": json.dumps({"wrongmove": {"quota_bytes": quota, "abort_incomplete_upload_days": abort_days}}),
        "APP_KEY_ID_WRONGMOVE": key_id,
        "APP_KEY_SECRET_WRONGMOVE": secret,
    }


class AppBucketsTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeGarage()
        self.server = serve(self.fake)
        self.url = "http://127.0.0.1:%d" % self.server.server_port

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def run_script(self, **kw):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            try:
                ab.main(env(self.url, **kw))
                code = 0
            except SystemExit as e:
                code = e.code if isinstance(e.code, int) else 1
                err.write(str(e.code))
        return code, out.getvalue() + err.getvalue()

    def test_first_run_makes_the_bucket_quota_key_and_grant(self):
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        [(bid, bucket)] = self.fake.buckets.items()
        self.assertEqual(bucket, {"alias": "wrongmove", "maxSize": QUOTA, "maxObjects": None, "lifecycleRules": RULES_1D})
        self.assertEqual(self.fake.keys, {KEY_ID: {"name": "app:wrongmove", "secret": SECRET}})
        self.assertEqual(self.fake.grants, {(bid, KEY_ID): {"read": True, "write": True, "owner": False}})
        self.assertNotIn(SECRET, output)

    def test_a_second_run_writes_nothing(self):
        self.run_script()
        self.fake.writes.clear()
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.fake.writes, [])

    def test_a_new_quota_is_set_on_the_existing_bucket(self):
        self.run_script()
        self.fake.writes.clear()
        code, _ = self.run_script(quota=10 * 1024**3)
        self.assertEqual(code, 0)
        self.assertEqual(
            self.fake.writes,
            [("UpdateBucket", {"quotas": {"maxSize": 10 * 1024**3, "maxObjects": None}})],
        )

    def test_lifecycle_rules_set_by_someone_else_are_replaced(self):
        self.run_script()
        [bucket] = self.fake.buckets.values()
        bucket["lifecycleRules"] = [{"ID": "other", "Status": "Enabled", "Expiration": {"Days": 3}}]
        self.fake.writes.clear()
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.fake.writes, [("UpdateBucket", {"lifecycleRules": RULES_1D})])
        self.assertEqual(bucket["lifecycleRules"], RULES_1D)

    def test_a_new_abort_age_is_set_on_the_existing_bucket(self):
        self.run_script()
        self.fake.writes.clear()
        code, _ = self.run_script(abort_days=3)
        self.assertEqual(code, 0)
        [(op, body)] = self.fake.writes
        self.assertEqual(body["lifecycleRules"][0]["AbortIncompleteMultipartUpload"], {"DaysAfterInitiation": 3})

    def test_a_missing_abort_age_stops_the_run_before_any_call(self):
        e = env(self.url)
        e["APP_BUCKETS"] = json.dumps({"wrongmove": {"quota_bytes": QUOTA}})
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                ab.main(e)
        self.assertEqual(self.fake.writes, [])

    def test_a_replaced_key_is_imported_and_the_old_one_deleted(self):
        self.run_script()
        new_id, new_secret = "GK" + "ef" * 12, "12" * 32
        code, output = self.run_script(key_id=new_id, secret=new_secret)
        self.assertEqual(code, 0, output)
        self.assertEqual(self.fake.keys, {new_id: {"name": "app:wrongmove", "secret": new_secret}})
        [(bid, kid)] = self.fake.grants
        self.assertEqual(kid, new_id)

    def test_other_keys_are_left_alone(self):
        self.fake.keys["GKcloudbackup000000000000"] = {"name": "cloud-backup", "secret": "x" * 64}
        self.fake.keys["GKcloudproject00000000000"] = {"name": "cloud:p/files", "secret": "y" * 64}
        code, _ = self.run_script()
        self.assertEqual(code, 0)
        self.assertEqual(len(self.fake.keys), 3)

    def test_a_key_id_with_another_secret_stops_the_run(self):
        self.fake.keys[KEY_ID] = {"name": "app:wrongmove", "secret": "ff" * 32}
        code, output = self.run_script()
        self.assertEqual(code, 1)
        self.assertIn(KEY_ID, output)
        self.assertNotIn(SECRET, output)
        self.assertNotIn("ff" * 32, output)

    def test_a_grant_without_write_or_with_owner_is_set_to_read_and_write(self):
        self.run_script()
        [grant] = self.fake.grants
        for drifted in ({"read": True, "write": False, "owner": False}, {"read": True, "write": True, "owner": True}):
            self.fake.grants[grant] = dict(drifted)
            code, _ = self.run_script()
            self.assertEqual(code, 0)
            self.assertEqual(self.fake.grants[grant], {"read": True, "write": True, "owner": False})

    def test_an_admin_api_error_stops_the_run(self):
        self.fake.fail = {"CreateBucket": 500}
        code, output = self.run_script()
        self.assertEqual(code, 1)
        self.assertIn("CreateBucket", output)
        self.assertEqual(self.fake.keys, {})

    def test_the_buckets_can_come_from_a_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "app_buckets.json"
            path.write_text(json.dumps({"wrongmove": {"quota_bytes": QUOTA, "abort_incomplete_upload_days": 1}}))
            e = env(self.url)
            e["APP_BUCKETS"] = "not json"
            e["APP_BUCKETS_FILE"] = str(path)
            with redirect_stdout(io.StringIO()):
                ab.main(e)
        [bucket] = self.fake.buckets.values()
        self.assertEqual(bucket["maxSize"], QUOTA)

    def test_a_missing_key_env_stops_the_run_before_any_call(self):
        e = env(self.url)
        del e["APP_KEY_SECRET_WRONGMOVE"]
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                ab.main(e)
        self.assertEqual(self.fake.writes, [])


if __name__ == "__main__":
    unittest.main()
