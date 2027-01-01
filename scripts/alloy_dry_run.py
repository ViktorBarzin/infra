#!/usr/bin/env python3
"""Run a committed Alloy log-shipping config over fixture files, offline.

Alloy has no dry-run mode like promtail's -stdin -dry-run, so this rewrites
only the edges of the config and keeps every stage as deployed:

  * loki.write "<name>" becomes loki.echo "<name>", which logs each entry it
    would have pushed (labels, line, timestamp) instead of sending it;
  * loki.source.journal "<name>" becomes a loki.source.file over a fixture,
    forwarding to the same place with the same relabel-free labels;
  * each file target's __path__ is pointed at a fixture or at nothing, and
    tail_from_end is turned off so the fixture is read from its start;
  * logging goes to JSON at info, the level loki.echo logs at.

Used by tests/devvm-alloy-redact.test.sh and
scripts/agent_api_trace_observability_test.py.

CLI: alloy_dry_run.py CONFIG [--journal FIXTURE] [--path OLD=FIXTURE ...]
     --expect N   prints one JSON object per shipped entry, in order.
"""

import argparse
import json
import os
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time

ALLOY = os.environ.get("ALLOY", "/usr/local/bin/alloy")


def alloy_available():
    return os.path.isfile(ALLOY) and os.access(ALLOY, os.X_OK)


def _block(src, header):
    """Return (start, end) of the block whose first line starts with header."""
    start = src.index(header)
    depth, i = 0, src.index("{", start)
    while True:
        c = src[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return start, i + 1
        elif c == "`":
            i = src.index("`", i + 1)
        elif c == '"':
            i += 1
            while src[i] != '"':
                i += 2 if src[i] == "\\" else 1
        elif c == "/" and src[i + 1] == "/":
            i = src.index("\n", i)
        i += 1


def rewrite(src, journal_fixture=None, paths=None):
    # loki.write -> loki.echo
    for name in re.findall(r'^loki\.write "([^"]+)"', src, re.M):
        s, e = _block(src, 'loki.write "%s"' % name)
        src = src[:s] + 'loki.echo "%s" { }' % name + src[e:]
        src = src.replace("loki.write.%s.receiver" % name,
                          "loki.echo.%s.receiver" % name)
    # Point each file target at its fixture, and every other one at nothing,
    # so a run never reads the box's real files.
    paths = paths or {}
    src = re.sub(r'__path__(\s*)= "([^"]*)"',
                 lambda m: '__path__%s= "%s"' % (
                     m.group(1), paths.get(m.group(2), "/nonexistent/alloy-dry-run")),
                 src)
    # loki.source.journal -> loki.source.file over the fixture
    for name in re.findall(r'^loki\.source\.journal "([^"]+)"', src, re.M):
        s, e = _block(src, 'loki.source.journal "%s"' % name)
        fwd = re.search(r"forward_to\s*=\s*(\[[^\]]*\])", src[s:e]).group(1)
        if journal_fixture:
            repl = ('loki.source.file "journal_fixture_%s" {\n'
                    '  targets = [{__path__ = "%s", job = "journal"}]\n'
                    '  forward_to = %s\n}' % (name, journal_fixture, fwd))
        else:
            repl = ""
        src = src[:s] + repl + src[e:]
    src = re.sub(r"tail_from_end\s*=\s*true", "tail_from_end = false", src)
    s, e = _block(src, "logging {")
    src = src[:s] + 'logging {\n  level = "info"\n  format = "json"\n}' + src[e:]
    return src


def run(config_path, expect, journal_fixture=None, paths=None,
        quiet_for=2.0, deadline=60.0):
    """Return (entries, raw_log); entries are dicts: labels, line, ts."""
    work = tempfile.mkdtemp(prefix="alloy-dry-run-")
    try:
        cfg = rewrite(open(config_path).read(), journal_fixture, paths)
        cfg_path = os.path.join(work, "config.alloy")
        with open(cfg_path, "w") as fh:
            fh.write(cfg)
        # Alloy refuses port 0, so take a free port from the kernel first.
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        argv = [ALLOY, "run", "--server.http.listen-addr=127.0.0.1:%d" % port,
                "--storage.path=" + os.path.join(work, "data"),
                "--disable-reporting", cfg_path]
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True)
        chunks, entries = [], []
        last = started = time.time()
        buf = ""
        try:
            os.set_blocking(proc.stdout.fileno(), False)
            while time.time() - started < deadline:
                ready, _, _ = select.select([proc.stdout], [], [], 0.25)
                if ready:
                    data = proc.stdout.read()
                    if data:
                        chunks.append(data)
                        buf += data
                        *lines, buf = buf.split("\n")
                        for line in lines:
                            try:
                                rec = json.loads(line)
                            except ValueError:
                                continue
                            if rec.get("msg") == "received log entry":
                                entries.append({
                                    "labels": rec.get("labels", ""),
                                    "line": rec.get("entry", ""),
                                    "ts": rec.get("entry_timestamp", ""),
                                })
                        last = time.time()
                        continue
                if len(entries) >= expect and time.time() - last > quiet_for:
                    break
                if proc.poll() is not None:
                    break
        finally:
            proc.terminate()
            try:
                proc.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()
        return entries, "".join(chunks)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("config")
    ap.add_argument("--journal")
    ap.add_argument("--path", action="append", default=[])
    ap.add_argument("--expect", type=int, required=True)
    a = ap.parse_args()
    paths = dict(p.split("=", 1) for p in a.path)
    entries, raw = run(a.config, a.expect, a.journal, paths)
    if len(entries) < a.expect:
        sys.stderr.write(raw[-3000:])
    for e in entries:
        print(json.dumps(e))


if __name__ == "__main__":
    main()
