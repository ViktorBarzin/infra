"""Tests for rules: which workflows a Forgejo push starts.

Run: python3 -m unittest discover -s ci/route
"""

import hashlib
import hmac
import unittest

import rules

ZERO = "0" * 40
A = "a" * 40
B = "b" * 40


def payload(ref="refs/heads/master", before=A, after=B, message="Fix a thing", total=1, repo="viktor/jobs"):
    return {
        "ref": ref,
        "before": before,
        "after": after,
        "total_commits": total,
        "head_commit": {"id": after, "message": message},
        "commits": [{"id": after, "message": message}],
        "repository": {"full_name": repo, "default_branch": "master", "private": True},
    }


class Signature(unittest.TestCase):
    def test_a_body_signed_with_the_secret_passes(self):
        body = b'{"ref":"refs/heads/master"}'
        sig = hmac.new(b"s3cret", body, hashlib.sha256).hexdigest()
        self.assertTrue(rules.signature_ok("s3cret", body, sig))

    def test_a_wrong_or_missing_signature_fails(self):
        body = b'{"ref":"refs/heads/master"}'
        sig = hmac.new(b"other", body, hashlib.sha256).hexdigest()
        self.assertFalse(rules.signature_ok("s3cret", body, sig))
        self.assertFalse(rules.signature_ok("s3cret", body, ""))
        self.assertFalse(rules.signature_ok("s3cret", body, None))

    def test_an_empty_secret_never_passes(self):
        # A Secret that failed to load must not turn the check off.
        self.assertFalse(rules.signature_ok("", b"x", hmac.new(b"", b"x", hashlib.sha256).hexdigest()))


class ParsePush(unittest.TestCase):
    def test_a_branch_push(self):
        p = rules.parse_push(payload())
        self.assertEqual((p.repo, p.kind, p.name, p.before, p.after), ("viktor/jobs", "branch", "master", A, B))

    def test_a_tag_push(self):
        p = rules.parse_push(payload(ref="refs/tags/v1.2.0", before=ZERO))
        self.assertEqual((p.kind, p.name), ("tag", "v1.2.0"))

    def test_a_deleted_branch_is_ignored(self):
        self.assertEqual(rules.parse_push(payload(after=ZERO)), rules.Ignored("deleted"))

    def test_a_commit_marked_skip_ci_is_ignored(self):
        for msg in ("Docs [skip ci]", "x\n\n[CI SKIP]", "[skip actions] y", "z [no ci]"):
            self.assertEqual(rules.parse_push(payload(message=msg)), rules.Ignored("skip-ci"), msg)

    def test_skip_ci_counts_only_on_the_pushed_tip(self):
        pl = payload(message="Real change")
        pl["commits"] = [{"id": A, "message": "older [skip ci]"}, {"id": B, "message": "Real change"}]
        self.assertIsInstance(rules.parse_push(pl), rules.Push)

    def test_a_repo_name_is_compared_lower_case(self):
        self.assertEqual(rules.parse_push(payload(repo="viktor/Website")).repo, "viktor/website")


class Glob(unittest.TestCase):
    # Woodpecker's (doublestar) semantics, which the relays used.
    def test_star_stays_in_one_folder(self):
        self.assertTrue(rules.glob_match("*.md", "README.md"))
        self.assertFalse(rules.glob_match("*.md", "docs/a.md"))

    def test_double_star_crosses_folders(self):
        self.assertTrue(rules.glob_match("docs/**", "docs/a/b.md"))
        self.assertTrue(rules.glob_match("**/*.md", "a/b/c.md"))
        self.assertTrue(rules.glob_match("**/*.md", "c.md"))
        self.assertFalse(rules.glob_match("docs/**", "docsx/a"))

    def test_braces_and_classes(self):
        self.assertTrue(rules.glob_match("{a,b}/*.ts", "b/x.ts"))
        self.assertTrue(rules.glob_match("file[0-9].txt", "file3.txt"))

    def test_braces_may_hold_a_slash(self):
        self.assertTrue(rules.glob_match("{src/**,package.json}", "src/a/b.py"))
        self.assertTrue(rules.glob_match("{src/**,package.json}", "package.json"))
        self.assertFalse(rules.glob_match("{src/**,package.json}", "docs/x"))

    def test_a_leading_bang_is_a_literal(self):
        # tv's relay listed "!**.md" in an include list; Woodpecker read it as
        # a pattern that matches nothing, so the converted rules drop it.
        self.assertFalse(rules.glob_match("!**.md", "README.md"))


class Paths(unittest.TestCase):
    def rule(self, **kw):
        return rules.Rule("build.yml", **kw)

    def test_include_needs_one_matching_file(self):
        r = self.rule(paths=("android/**",))
        self.assertTrue(rules.paths_match(r, ["README.md", "android/app.kt"]))
        self.assertFalse(rules.paths_match(r, ["README.md"]))

    def test_ignore_skips_only_when_every_file_matches(self):
        r = self.rule(paths_ignore=("docs/**", "**/*.md"))
        self.assertFalse(rules.paths_match(r, ["docs/a.txt", "x/y.md"]))
        self.assertTrue(rules.paths_match(r, ["docs/a.txt", "src/main.py"]))

    def test_unknown_files_build(self):
        r = self.rule(paths=("android/**",))
        self.assertTrue(rules.paths_match(r, None))

    def test_no_changed_files_build(self):
        # Woodpecker built an empty commit; keep that.
        self.assertTrue(rules.paths_match(self.rule(paths=("android/**",)), []))


class ParseRules(unittest.TestCase):
    def test_no_file_means_build_yml_on_the_default_branch(self):
        rs = rules.parse_rules(None)
        self.assertEqual([r.workflow for r in rs], ["build.yml"])
        self.assertIsNone(rs[0].branches)

    def test_a_file_lists_every_workflow(self):
        text = """
workflows:
  android.yml:
    paths: [android/**, .github/workflows/android.yml]
    hosted-only: true
  tracker.yml:
    branches: [master, main]
  release.yml:
    branches: []
    tags: [v*]
"""
        rs = {r.workflow: r for r in rules.parse_rules(text)}
        self.assertEqual(set(rs), {"android.yml", "tracker.yml", "release.yml"})
        self.assertTrue(rs["android.yml"].hosted_only)
        self.assertEqual(rs["android.yml"].paths, ("android/**", ".github/workflows/android.yml"))
        self.assertEqual(rs["tracker.yml"].branches, ("master", "main"))
        self.assertEqual(rs["release.yml"].branches, ())
        self.assertEqual(rs["release.yml"].tags, ("v*",))

    def test_unknown_keys_are_an_error_not_ignored(self):
        with self.assertRaises(rules.RulesError):
            rules.parse_rules("workflows:\n  build.yml:\n    path: [a/**]\n")

    def test_a_workflow_name_must_be_a_file_name(self):
        with self.assertRaises(rules.RulesError):
            rules.parse_rules("workflows:\n  ../x.yml: {}\n")


class Decide(unittest.TestCase):
    def push(self, **kw):
        return rules.parse_push(payload(**kw))

    def test_default_rules_build_a_push_to_the_default_branch(self):
        d = rules.decide(self.push(), rules.parse_rules(None), "master", ["a.py"])
        self.assertEqual([(x.workflow, x.start) for x in d], [("build.yml", True)])

    def test_default_rules_skip_another_branch_and_tags(self):
        rs = rules.parse_rules(None)
        self.assertFalse(rules.decide(self.push(ref="refs/heads/feature"), rs, "master", ["a"])[0].start)
        self.assertFalse(rules.decide(self.push(ref="refs/tags/v1"), rs, "master", ["a"])[0].start)

    def test_a_tag_rule_matches_its_pattern_only(self):
        rs = rules.parse_rules("workflows:\n  release.yml:\n    branches: []\n    tags: [python-v*]\n")
        self.assertTrue(rules.decide(self.push(ref="refs/tags/python-v0.2.0"), rs, "master", None)[0].start)
        self.assertFalse(rules.decide(self.push(ref="refs/tags/go/v0.2.0"), rs, "master", None)[0].start)
        self.assertFalse(rules.decide(self.push(), rs, "master", ["a"])[0].start)

    def test_a_branch_glob_matches_every_branch(self):
        rs = rules.parse_rules("workflows:\n  ci.yml:\n    branches: ['**']\n")
        self.assertTrue(rules.decide(self.push(ref="refs/heads/wizard/x"), rs, "master", ["a"])[0].start)

    def test_path_rules_apply_to_tags_too(self):
        rs = rules.parse_rules("workflows:\n  b.yml:\n    tags: [v*]\n    paths: [web/**]\n")
        self.assertTrue(rules.decide(self.push(ref="refs/tags/v1"), rs, "master", None)[0].start)

    def test_a_skip_says_why(self):
        rs = rules.parse_rules("workflows:\n  b.yml:\n    paths: [web/**]\n")
        d = rules.decide(self.push(), rs, "master", ["api/x.py"])[0]
        self.assertEqual((d.start, d.reason), (False, "paths"))


class ChangedFilesKnown(unittest.TestCase):
    def test_a_new_branch_or_a_long_push_has_unknown_files(self):
        self.assertFalse(rules.files_knowable(rules.parse_push(payload(before=ZERO))))
        self.assertFalse(rules.files_knowable(rules.parse_push(payload(total=16))))
        self.assertTrue(rules.files_knowable(rules.parse_push(payload(total=15))))


class OptIn(unittest.TestCase):
    def test_lines_comments_and_case(self):
        listed = rules.parse_opt_in("# who builds\nviktor/Website\n\n viktor/jobs  # app\n")
        self.assertEqual(listed, {"viktor/website", "viktor/jobs"})


class GitHubMirror(unittest.TestCase):
    def test_the_github_push_mirror_names_the_repo(self):
        mirrors = [{"remote_address": "https://github.com/ViktorBarzin/jobs.git"}]
        self.assertEqual(rules.github_repo(mirrors), "ViktorBarzin/jobs")

    def test_a_fork_with_the_same_name_maps_to_its_own_mirror(self):
        # emo/jobs mirrors to emo's GitHub, never to ViktorBarzin/jobs.
        self.assertEqual(rules.github_repo([{"remote_address": "https://github.com/emo/jobs"}]), "emo/jobs")

    def test_no_or_two_github_mirrors_map_to_nothing(self):
        self.assertIsNone(rules.github_repo([]))
        self.assertIsNone(rules.github_repo([{"remote_address": "https://codeberg.org/x/y.git"}]))
        two = [{"remote_address": "https://github.com/a/x.git"}, {"remote_address": "https://github.com/b/x.git"}]
        self.assertIsNone(rules.github_repo(two))


if __name__ == "__main__":
    unittest.main()
