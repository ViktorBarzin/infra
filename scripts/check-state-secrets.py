#!/usr/bin/env python3
"""Fail on HCL that puts a Secret value into a Stack state (ADR-0046).

A Stack holds Secret references. This check finds the four shapes that save a
Secret value in state:

  data "vault_kv_secret_v2" / data "vault_generic_secret"   whole Vault path read
  resource "kubernetes_secret(_v1)" with data/string_data/binary_data
  resource "random_password"                                 (ephemeral is fine)
  resource "helm_release" with set_sensitive                 (set_wo is fine)

An address listed in the ```lint-allow block of docs/agents/residual-secrets.md
is a Residual secret and passes. A listed address that no longer exists fails
too, so the list stays true. Only git-tracked .tf files count: terragrunt
writes its generated files untracked.

Usage:  check-state-secrets.py [repo-root]     (default: the repo of this script)
Exit:   0 clean, 1 findings, 2 setup error
Tests:  python3 scripts/check_state_secrets_test.py
"""

import os
import re
import subprocess
import sys

RESIDUAL_DOC = "docs/agents/residual-secrets.md"
BLOCK = re.compile(r'^(resource|data)\s+"([^"]+)"\s+"([^"]+)"\s*\{')
VALUE_ATTRS = re.compile(r'^\s*(data|string_data|binary_data)\s*(=|\{)')
EMPTY_MAP = re.compile(r'^\s*data\s*=\s*\{\s*\}\s*$')
SET_SENSITIVE = re.compile(r'^\s*(set_sensitive\s*(=|\{)|dynamic\s+"set_sensitive")')
HEREDOC = re.compile(r'<<-?\s*([A-Za-z_][A-Za-z0-9_]*)\s*$')
REASON = {
    "vault": "whole-path Vault read: use an ephemeral read, an ExternalSecret or modules/vault/kv_field",
    "secret": "kubernetes Secret with values: use an ExternalSecret",
    "random": "random_password in state: use modules/vault/generated_secret",
    "helm": "helm set_sensitive value in state: use existingSecret or set_wo",
}


class Lexer:
    """Tracks brace depth across lines, skipping strings, comments and heredocs."""

    def __init__(self):
        self.depth = 0
        self.stack = []  # "str" or "interp" frames, innermost last
        self.heredoc = None
        self.comment = False

    def feed(self, line):
        if self.heredoc:
            if line.strip() == self.heredoc:
                self.heredoc = None
            return
        i, n = 0, len(line)
        while i < n:
            c, nxt = line[i], line[i + 1:i + 2]
            if self.comment:
                if c == "*" and nxt == "/":
                    self.comment = False
                    i += 1
            elif self.stack and self.stack[-1] == "str":
                if c == "\\":
                    i += 1
                elif c == '"':
                    self.stack.pop()
                elif c in "$%" and nxt == "{":
                    if line[i - 1:i] == c:  # $${ is a literal
                        pass
                    else:
                        self.stack.append("interp")
                        i += 1
            else:
                if c == "#" or (c == "/" and nxt == "/"):
                    break
                if c == "/" and nxt == "*":
                    self.comment = True
                    i += 1
                elif c == '"':
                    self.stack.append("str")
                elif c == "{":
                    if self.stack:
                        self.stack.append("brace")
                    else:
                        self.depth += 1
                elif c == "}":
                    if self.stack:
                        self.stack.pop()
                    else:
                        self.depth -= 1
                elif c == "<" and not self.stack:
                    m = HEREDOC.match(line[i:])
                    if m:
                        self.heredoc = m.group(1)
                        return
            i += 1


def scan_file(path, rel_dir):
    """Yield (address, kind) for each finding in one .tf file."""
    lex = Lexer()
    block = None  # (address, type, kind-or-None, flagged)
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            top = lex.depth == 0 and not lex.stack and not lex.heredoc and not lex.comment
            at_body = block and lex.depth == 1 and not lex.stack and not lex.heredoc and not lex.comment
            if top:
                m = BLOCK.match(line)
                if m:
                    mode, typ, name = m.groups()
                    addr = f"{rel_dir}:{'data.' if mode == 'data' else ''}{typ}.{name}"
                    block = [addr, mode, typ, False]
                    if mode == "data" and typ in ("vault_kv_secret_v2", "vault_generic_secret"):
                        yield addr, "vault"
                    elif mode == "resource" and typ == "random_password":
                        yield addr, "random"
            elif at_body and not block[3]:
                _, mode, typ, _ = block
                if mode == "resource" and typ in ("kubernetes_secret", "kubernetes_secret_v1"):
                    if VALUE_ATTRS.match(line) and not EMPTY_MAP.match(line):
                        block[3] = True
                        yield block[0], "secret"
                elif mode == "resource" and typ == "helm_release" and SET_SENSITIVE.match(line):
                    block[3] = True
                    yield block[0], "helm"
            lex.feed(line)
            if lex.depth == 0 and not lex.stack and not lex.heredoc:
                block = None


def read_allowlist(root):
    path = os.path.join(root, RESIDUAL_DOC)
    if not os.path.exists(path):
        return None
    allow, inside = set(), False
    for line in open(path, encoding="utf-8"):
        s = line.strip()
        if s.startswith("```lint-allow"):
            inside = True
        elif inside and s.startswith("```"):
            inside = False
        elif inside and s and not s.startswith("#"):
            allow.add(s.split()[0])
    return allow


def tracked_tf(root):
    out = subprocess.run(["git", "-C", root, "ls-files", "-z", "--", "*.tf"],
                         capture_output=True, text=True, check=True).stdout
    for rel in out.split("\0"):
        if rel and rel.startswith(("stacks/", "modules/")) and os.path.exists(os.path.join(root, rel)):
            yield rel


def main():
    root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), ".."))
    allow = read_allowlist(root)
    if allow is None:
        print(f"check-state-secrets: {RESIDUAL_DOC} not found", file=sys.stderr)
        return 2
    found = {}
    for rel in tracked_tf(root):
        for addr, kind in scan_file(os.path.join(root, rel), os.path.dirname(rel)):
            found.setdefault(addr, kind)
    bad = sorted(a for a in found if a not in allow)
    stale = sorted(allow - set(found))
    for a in bad:
        print(f"{a}: {REASON[found[a]]}")
    for a in stale:
        print(f"{a}: listed in {RESIDUAL_DOC} but not found; remove it from the lint-allow block")
    if bad or stale:
        print(f"\ncheck-state-secrets: {len(bad)} Secret value(s) outside the residual list, {len(stale)} stale entr(ies).")
        print(f"A Residual secret goes in {RESIDUAL_DOC} (table row plus lint-allow entry).")
        return 1
    print(f"check-state-secrets: ok ({len(found)} listed Residual secret address(es))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
