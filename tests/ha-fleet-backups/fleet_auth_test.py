"""fleet-auth (stacks/ha-fleet-backups/files/fleet_auth.py), as rclone runs it.

rclone's --auth-proxy starts the program once per new login, with the mode
as its argument and {"client_ip","pass","user"} on stdin, pretty-printed with
sorted keys. Each test runs the real file the same way. Run by
tests/ha-fleet-backups.test.sh; needs python3 only.
"""

import hashlib
import json
import os
import subprocess
import sys
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(REPO, "stacks", "ha-fleet-backups", "files", "fleet_auth.py")

MASTER = "example-master-0123456789abcdef"
ADMIN = "example-admin-password-0123456789"
S3_SECRET = "example-s3-secret-0123456789abcdef"
ENV = {
    "MASTER": MASTER,
    "ADMIN_PASSWORD": ADMIN,
    "S3_ENDPOINT": "http://garage.garage.svc.cluster.local:3900",
    "S3_REGION": "garage",
    "S3_BUCKET": "ha-fleet-backups",
    "S3_ACCESS_KEY_ID": "GKexample0123456789abcdef",
    "S3_SECRET_ACCESS_KEY": S3_SECRET,
    "REVOKED_LOGINS": "sim3:1 other:4",
}


def site_password(slug, n, master=MASTER):
    return hashlib.sha256(f"{master}:{slug}:{n}".encode()).hexdigest()


def run(mode, user, password, env=None, stdin=None):
    if stdin is None:
        stdin = json.dumps({"client_ip": "10.10.1.2:51234", "pass": password, "user": user}, indent="\t", sort_keys=True)
    full_env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}
    full_env.update(ENV if env is None else env)
    args = [sys.executable, "-I", SCRIPT] + ([mode] if mode is not None else [])
    return subprocess.run(args, input=stdin, capture_output=True, text=True, env=full_env, timeout=10)


class FleetAuth(unittest.TestCase):
    def assert_root(self, r, root):
        self.assertEqual(r.returncode, 0, r.stderr)
        cfg = json.loads(r.stdout)
        self.assertEqual(cfg["_root"], root)
        self.assertEqual(cfg["type"], "s3")
        self.assertEqual(cfg["provider"], "Other")
        self.assertEqual(cfg["endpoint"], ENV["S3_ENDPOINT"])
        self.assertEqual(cfg["region"], "garage")
        self.assertEqual(cfg["access_key_id"], ENV["S3_ACCESS_KEY_ID"])
        self.assertEqual(cfg["secret_access_key"], S3_SECRET)
        self.assertEqual(cfg["force_path_style"], "true")
        # The app key reads and writes the bucket but does not own it.
        self.assertEqual(cfg["no_check_bucket"], "true")
        # backup.nightly-full: every Site uploads at 02:00 at once. One part
        # in flight per upload keeps each to about 10 MiB of the front's memory.
        self.assertEqual(cfg["upload_concurrency"], "1")
        self.assertEqual(cfg["chunk_size"], "5Mi")
        for v in cfg.values():
            self.assertIsInstance(v, str)

    def assert_refused(self, r, *secrets):
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        for s in (MASTER, ADMIN, S3_SECRET) + secrets:
            if s:
                self.assertNotIn(s, r.stderr)

    # backup.own-folder: a Site login is rooted at its own folder.
    def test_site_login_roots_at_own_folder(self):
        self.assert_root(run("sites", "site-sim1-v1", site_password("sim1", 1)), "ha-fleet-backups/sites/sim1")
        self.assert_root(run("sites", "site-sim2-v1", site_password("sim2", 1)), "ha-fleet-backups/sites/sim2")

    # backup.own-login: a slug with dashes and digits, and a later version.
    def test_site_login_slug_forms(self):
        self.assert_root(run("sites", "site-a-v1-v1", site_password("a-v1", 1)), "ha-fleet-backups/sites/a-v1")
        self.assert_root(run("sites", "site-sim1-v12", site_password("sim1", 12)), "ha-fleet-backups/sites/sim1")

    # backup.own-login: the password of another Site, or another version, is refused.
    def test_site_login_wrong_password(self):
        self.assert_refused(run("sites", "site-sim1-v1", site_password("sim2", 1)))
        self.assert_refused(run("sites", "site-sim1-v1", site_password("sim1", 2)))
        self.assert_refused(run("sites", "site-sim1-v1", site_password("sim1", 1, master="other")))
        self.assert_refused(run("sites", "site-sim1-v1", ""))
        self.assert_refused(run("sites", "site-sim1-v1", site_password("sim1", 1).upper()))

    # backup.own-login: replacing one Site's login leaves the others working.
    def test_revoked_login_refused_next_version_works(self):
        self.assert_refused(run("sites", "site-sim3-v1", site_password("sim3", 1)))
        self.assert_refused(run("golden", "site-sim3-v1", site_password("sim3", 1)))
        self.assert_root(run("sites", "site-sim3-v2", site_password("sim3", 2)), "ha-fleet-backups/sites/sim3")
        self.assert_root(run("sites", "site-sim1-v1", site_password("sim1", 1)), "ha-fleet-backups/sites/sim1")

    def test_bad_usernames_refused(self):
        for user in ("site-SIM1-v1", "site-sim1-v0", "site-sim1-v01", "site-sim1", "sim1-v1", "site--v1",
                     "site-../x-v1", "site-sim1/x-v1", "site-sim1-v1 ", " site-sim1-v1", "site-s-v1",
                     "site-" + "a" * 32 + "-v1", "admin", ""):
            with self.subTest(user=user):
                self.assert_refused(run("sites", user, "x"))

    # golden.private: any valid Site login reads golden/, nothing else does.
    def test_golden_mode(self):
        self.assert_root(run("golden", "site-sim1-v1", site_password("sim1", 1)), "ha-fleet-backups/golden")
        self.assert_refused(run("golden", "site-sim1-v1", site_password("sim2", 1)))
        self.assert_refused(run("golden", "admin", ADMIN), ADMIN)

    def test_admin_only_on_all(self):
        self.assert_root(run("all", "admin", ADMIN), "ha-fleet-backups")
        self.assert_refused(run("all", "admin", ADMIN + "x"))
        self.assert_refused(run("all", "admin", ""))
        self.assert_refused(run("sites", "admin", ADMIN), ADMIN)
        self.assert_refused(run("all", "site-sim1-v1", site_password("sim1", 1)))

    def test_empty_secrets_refuse_everything(self):
        env = dict(ENV, MASTER="", ADMIN_PASSWORD="")
        self.assert_refused(run("all", "admin", "", env=env))
        empty_master = hashlib.sha256(b":sim1:1").hexdigest()
        self.assert_refused(run("sites", "site-sim1-v1", empty_master, env=env))
        env = {k: v for k, v in ENV.items() if k not in ("MASTER", "ADMIN_PASSWORD")}
        self.assert_refused(run("all", "admin", "", env=env))
        self.assert_refused(run("sites", "site-sim1-v1", empty_master, env=env))

    def test_bad_mode_or_input_refused(self):
        good = site_password("sim1", 1)
        self.assert_refused(run(None, "site-sim1-v1", good))
        self.assert_refused(run("other", "site-sim1-v1", good))
        self.assert_refused(run("sites", "", "", stdin="not json"))
        self.assert_refused(run("sites", "", "", stdin="[]"))
        self.assert_refused(run("sites", "", "", stdin=json.dumps({"user": "site-sim1-v1", "pass": 1})))
        self.assert_refused(run("sites", "", "", stdin=json.dumps({"user": "site-sim1-v1"})))
        # A non-ASCII password is refused, not a crash that prints a trace.
        r = run("sites", "site-sim1-v1", "pässwörd")
        self.assert_refused(r)
        self.assertNotIn("Traceback", r.stderr)

    def test_refusal_names_user_not_password(self):
        r = run("sites", "site-sim1-v1", "wrong-password-value")
        self.assert_refused(r, "wrong-password-value")
        self.assertIn("site-sim1-v1", r.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
