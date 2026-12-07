#!/usr/bin/env python3
"""Tests for scripts/check-state-secrets.py (ADR-0046 CI lint).

Each test builds a small git repo with .tf files and a residual list, runs the
check as a subprocess, and asserts on its exit code and the addresses it names.
Run: python3 scripts/check_state_secrets_test.py
"""

import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

CHECK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check-state-secrets.py")


def residual_doc(entries):
    body = "\n".join(entries)
    return f"# Residual secrets\n\nSome prose.\n\n```lint-allow\n{body}\n```\n"


class Repo:
    def __init__(self, files, allow=()):
        self.dir = tempfile.TemporaryDirectory()
        root = self.dir.name
        files = dict(files)
        files.setdefault("docs/agents/residual-secrets.md", residual_doc(allow))
        for rel, text in files.items():
            path = os.path.join(root, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(textwrap.dedent(text))
        subprocess.run(["git", "init", "-q", root], check=True)
        subprocess.run(["git", "-C", root, "add", "-A"], check=True)

    def untracked(self, rel, text):
        path = os.path.join(self.dir.name, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(textwrap.dedent(text))

    def run(self):
        r = subprocess.run([sys.executable, CHECK, self.dir.name], capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr


class CheckStateSecrets(unittest.TestCase):
    def check(self, files, allow=()):
        repo = Repo(files, allow)
        try:
            return repo.run()
        finally:
            repo.dir.cleanup()

    def test_clean_repo_passes(self):
        rc, out = self.check({"stacks/a/main.tf": 'resource "null_resource" "x" {}\n'})
        self.assertEqual(rc, 0, out)

    def test_whole_path_vault_read_fails(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            data "vault_kv_secret_v2" "app" {
              mount = "secret"
              name  = "app"
            }
        '''})
        self.assertEqual(rc, 1)
        self.assertIn("stacks/a:data.vault_kv_secret_v2.app", out)

    def test_vault_generic_secret_data_fails(self):
        rc, out = self.check({"stacks/a/main.tf": 'data "vault_generic_secret" "x" {\n  path = "secret/x"\n}\n'})
        self.assertEqual(rc, 1)
        self.assertIn("stacks/a:data.vault_generic_secret.x", out)

    def test_ephemeral_vault_read_passes(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            ephemeral "vault_kv_secret_v2" "app" {
              mount = "secret"
              name  = "app"
            }
        '''})
        self.assertEqual(rc, 0, out)

    def test_kubernetes_secret_with_data_fails(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            resource "kubernetes_secret" "s" {
              metadata {
                name = "s"
              }
              data = {
                password = var.p
              }
            }
            resource "kubernetes_secret_v1" "t" {
              metadata {
                name = "t"
              }
              string_data = {
                k = "v"
              }
            }
        '''})
        self.assertEqual(rc, 1)
        self.assertIn("stacks/a:kubernetes_secret.s", out)
        self.assertIn("stacks/a:kubernetes_secret_v1.t", out)

    def test_kubernetes_secret_without_values_passes(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            resource "kubernetes_secret" "empty" {
              metadata {
                name = "e"
                labels = {
                  data = "not-a-secret-attribute"
                }
              }
              data = {}
              type = "Opaque"
            }
            resource "kubernetes_secret_v1" "wo" {
              metadata {
                name = "w"
              }
              data_wo          = { k = ephemeral.random_password.p.result }
              data_wo_revision = 1
            }
        '''})
        self.assertEqual(rc, 0, out)

    def test_random_password_resource_fails_and_ephemeral_passes(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            resource "random_password" "p" {
              length = 32
            }
            ephemeral "random_password" "q" {
              length = 32
            }
            resource "random_string" "r" {
              length = 8
            }
        '''})
        self.assertEqual(rc, 1)
        self.assertIn("stacks/a:random_password.p", out)
        self.assertNotIn("random_password.q", out)
        self.assertNotIn("random_string.r", out)

    def test_helm_set_sensitive_fails_and_plain_set_passes(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            resource "helm_release" "bad" {
              name = "bad"
              set_sensitive = [{
                name  = "adminPassword"
                value = var.p
              }]
            }
            resource "helm_release" "bad2" {
              name = "bad2"
              set_sensitive {
                name  = "x"
                value = var.p
              }
            }
            resource "helm_release" "good" {
              name = "good"
              set = [{
                name  = "replicas"
                value = "1"
              }]
              set_wo = [{
                name  = "token"
                value = ephemeral.vault_kv_secret_v2.x.data.token
              }]
            }
        '''})
        self.assertEqual(rc, 1)
        self.assertIn("stacks/a:helm_release.bad", out)
        self.assertIn("stacks/a:helm_release.bad2", out)
        self.assertNotIn("helm_release.good", out)

    def test_allowlisted_address_passes(self):
        rc, out = self.check(
            {"stacks/a/main.tf": 'resource "random_password" "p" {\n  length = 8\n}\n',
             "modules/m/main.tf": 'data "vault_kv_secret_v2" "one" {\n  name = "x"\n}\n'},
            allow=["stacks/a:random_password.p", "modules/m:data.vault_kv_secret_v2.one"])
        self.assertEqual(rc, 0, out)

    def test_stale_allowlist_entry_fails(self):
        rc, out = self.check({"stacks/a/main.tf": 'resource "null_resource" "x" {}\n'},
                             allow=["stacks/a:random_password.gone"])
        self.assertEqual(rc, 1)
        self.assertIn("stacks/a:random_password.gone", out)

    def test_braces_and_keywords_in_strings_heredocs_and_comments(self):
        rc, out = self.check({"stacks/a/main.tf": '''
            # resource "random_password" "commented" {}
            /*
            data "vault_kv_secret_v2" "in_block_comment" {}
            */
            resource "kubernetes_config_map" "c" {
              metadata {
                name = "c"
              }
              data = {
                "script.sh" = <<-EOT
                  }
                  resource "random_password" "in_heredoc" {}
                  data = { a = "b" }
                EOT
                brace = "}${jsonencode({ a = "}" })}"
              }
            }
            resource "kubernetes_secret" "after" {
              metadata {
                name = "after"
              }
            }
        '''})
        self.assertEqual(rc, 0, out)

    def test_untracked_generated_files_are_ignored(self):
        repo = Repo({"stacks/a/main.tf": 'resource "null_resource" "x" {}\n'})
        repo.untracked("stacks/a/cloudflare_provider.tf", 'data "vault_kv_secret_v2" "cf" {\n  name = "platform"\n}\n')
        rc, out = repo.run()
        repo.dir.cleanup()
        self.assertEqual(rc, 0, out)

    def test_missing_residual_list_fails(self):
        repo = Repo({"stacks/a/main.tf": 'resource "null_resource" "x" {}\n'})
        os.remove(os.path.join(repo.dir.name, "docs/agents/residual-secrets.md"))
        rc, out = repo.run()
        repo.dir.cleanup()
        self.assertEqual(rc, 2)


if __name__ == "__main__":
    unittest.main()
