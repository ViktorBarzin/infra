"""Tests for migrate.py on real workflow shapes (cloud, tv, portal-immich-frame).

Run: python3 -m unittest discover -s ci/route
"""

import pathlib
import tempfile
import textwrap
import unittest

import yaml

import migrate
import rules

CLI_RELEASE = textwrap.dedent(
    """\
    name: Release the CLI

    on:
      push:
        branches: [master]
        paths:
          - "cli/package.json"
          - ".github/workflows/cli-release.yml"
      workflow_dispatch: {}

    jobs:
      build:
        runs-on: ubuntu-latest
        steps:
          - run: echo hi
      publish:
        needs: build
        runs-on: ubuntu-24.04
        steps:
          - run: echo publish
      mac:
        runs-on: macos-15
        steps:
          - run: echo mac
    """
)

TV_BUILD = textwrap.dedent(
    """\
    name: Build and Push
    on:
      push:
        branches: [master]
        # Documentation never reaches the image.
        paths-ignore:
          - "docs/**"
          - "**.md"
      workflow_dispatch: {}
    jobs:
      build:
        runs-on: ubuntu-latest
        steps:
          - run: echo build
    """
)

TAG_BUILD = textwrap.dedent(
    """\
    on:
      push:
        tags: ['v*']
      # Lets a build be exercised without publishing anything.
      workflow_dispatch:
    jobs:
      apk:
        runs-on: ubuntu-latest
        steps:
          - run: echo apk
    """
)

PLAIN_BUILD = textwrap.dedent(
    """\
    on:
      push:
        branches: [master]
      workflow_dispatch: {}
    jobs:
      build:
        runs-on: ubuntu-latest
        steps:
          - run: echo build
    """
)

DISPATCH_ONLY = textwrap.dedent(
    """\
    on:
      workflow_dispatch: {}
    jobs:
      a:
        runs-on: ubuntu-latest
        steps:
          - run: echo a
    """
)


def on(doc):
    w = yaml.safe_load(doc)
    return w.get(True, w.get("on"))


class Workflow(unittest.TestCase):
    def test_push_goes_and_the_runner_input_comes(self):
        new, trigger = migrate.migrate_workflow(CLI_RELEASE)
        self.assertNotIn("push", on(new))
        runner = on(new)["workflow_dispatch"]["inputs"]["runner"]
        self.assertEqual(runner["default"], "ubuntu-latest")
        self.assertEqual(trigger.branches, ["master"])
        self.assertEqual(trigger.paths, ["cli/package.json", ".github/workflows/cli-release.yml"])

    def test_ubuntu_jobs_read_the_input_and_others_keep_their_runner(self):
        new, _ = migrate.migrate_workflow(CLI_RELEASE)
        jobs = yaml.safe_load(new)["jobs"]
        self.assertEqual(jobs["build"]["runs-on"], "${{ inputs.runner || 'ubuntu-latest' }}")
        self.assertEqual(jobs["publish"]["runs-on"], "${{ inputs.runner || 'ubuntu-24.04' }}")
        self.assertEqual(jobs["mac"]["runs-on"], "macos-15")

    def test_paths_ignore_and_its_comment_move_to_the_trigger(self):
        new, trigger = migrate.migrate_workflow(TV_BUILD)
        self.assertEqual(trigger.paths_ignore, ["docs/**", "**.md"])
        self.assertIn("# Documentation never reaches the image.", trigger.comments)
        self.assertNotIn("Documentation never", new)

    def test_a_tag_trigger_and_a_bare_dispatch(self):
        new, trigger = migrate.migrate_workflow(TAG_BUILD)
        self.assertEqual(trigger.tags, ["v*"])
        self.assertEqual(trigger.branches, [])
        self.assertIn("runner", on(new)["workflow_dispatch"]["inputs"])
        self.assertIn("# Lets a build be exercised", new)

    def test_a_bare_push_runs_on_every_branch_and_tag(self):
        bare = "on:\n  push:\n  pull_request:\njobs:\n  t:\n    runs-on: ubuntu-latest\n    steps:\n      - run: x\n"
        _, trigger = migrate.migrate_workflow(bare)
        (rule,) = rules.parse_rules(migrate.rules_file({"t.yml": trigger}))
        self.assertEqual((rule.branches, rule.tags), (("**",), ("**",)))

    def test_a_push_only_gate_now_means_the_dispatch(self):
        gated = (
            "on:\n  push:\n    branches: [main]\n  pull_request:\njobs:\n  deploy:\n"
            "    if: github.event_name == 'push' && github.ref == 'refs/heads/main'\n"
            "    runs-on: ubuntu-latest\n    steps:\n      - run: x\n"
        )
        new, _ = migrate.migrate_workflow(gated)
        self.assertEqual(
            yaml.safe_load(new)["jobs"]["deploy"]["if"],
            "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main'",
        )

    def test_a_file_that_is_not_a_workflow_is_left_alone(self):
        self.assertEqual(migrate.migrate_workflow("# only a comment\n"), ("# only a comment\n", None))

    def test_a_workflow_without_push_is_left_alone(self):
        self.assertEqual(migrate.migrate_workflow(DISPATCH_ONLY), (DISPATCH_ONLY, None))


class RulesFile(unittest.TestCase):
    """The .ci-route.yml migrate writes, as ci-route's own parser reads it."""

    def test_each_workflow_gets_a_rule_with_its_filters(self):
        _, cli = migrate.migrate_workflow(CLI_RELEASE)
        _, tv = migrate.migrate_workflow(TV_BUILD)
        _, tag = migrate.migrate_workflow(TAG_BUILD)
        text = migrate.rules_file({"cli-release.yml": cli, "build.yml": tv, "apk.yml": tag})
        got = {r.workflow: r for r in rules.parse_rules(text)}
        self.assertEqual(got["cli-release.yml"], rules.Rule(
            "cli-release.yml", branches=("master",), paths=("cli/package.json", ".github/workflows/cli-release.yml")))
        self.assertEqual(got["build.yml"], rules.Rule("build.yml", branches=("master",), paths_ignore=("docs/**", "**.md")))
        # A tag-only workflow builds no branch push.
        self.assertEqual(got["apk.yml"], rules.Rule("apk.yml", branches=(), tags=("v*",)))
        self.assertIn("# Documentation never reaches the image.", text)

    def test_build_yml_on_the_default_branch_needs_no_file(self):
        _, trigger = migrate.migrate_workflow(PLAIN_BUILD)
        self.assertIsNone(migrate.rules_file({"build.yml": trigger}))
        # The same trigger on a repo whose default branch is main needs one.
        (rule,) = rules.parse_rules(migrate.rules_file({"build.yml": trigger}, "main"))
        self.assertEqual(rule.branches, ("master",))


class Repo(unittest.TestCase):
    def repo(self, workflows):
        root = pathlib.Path(tempfile.mkdtemp()) / "demo"
        (root / ".github" / "workflows").mkdir(parents=True)
        for name, text in workflows.items():
            (root / ".github" / "workflows" / name).write_text(text)
        self.addCleanup(lambda: __import__("shutil").rmtree(root.parent))
        return root

    def test_a_repo_gets_rules_and_no_woodpecker_pipeline(self):
        root = self.repo({"build.yml": TV_BUILD})
        triggers, _, wrote = migrate.migrate_repo(root)
        self.assertEqual(list(triggers), ["build.yml"])
        self.assertTrue(wrote)
        self.assertFalse((root / ".woodpecker").exists())
        self.assertNotIn("push", on((root / ".github/workflows/build.yml").read_text()))
        (rule,) = rules.parse_rules((root / ".ci-route.yml").read_text())
        self.assertEqual(rule.paths_ignore, ("docs/**", "**.md"))
        # A second run finds no push trigger and changes nothing.
        self.assertEqual(migrate.migrate_repo(root), ({}, [], False))

    def test_the_default_build_writes_no_rules_file(self):
        root = self.repo({"build.yml": PLAIN_BUILD})
        _, _, wrote = migrate.migrate_repo(root)
        self.assertFalse(wrote)
        self.assertFalse((root / ".ci-route.yml").exists())

    def test_an_existing_rules_file_is_never_overwritten(self):
        root = self.repo({"build.yml": TV_BUILD})
        (root / ".ci-route.yml").write_text("workflows: {}\n")
        with self.assertRaises(SystemExit):
            migrate.migrate_repo(root)
        self.assertIn("push", on((root / ".github/workflows/build.yml").read_text()))

    def test_a_negated_path_is_flagged(self):
        negated = TV_BUILD.replace('- "**.md"', '- "!**.md"')
        _, warnings, _ = migrate.migrate_repo(self.repo({"build.yml": negated}), check=True)
        self.assertTrue(any("!**.md" in w for w in warnings), warnings)


if __name__ == "__main__":
    unittest.main()
