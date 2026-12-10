#!/usr/bin/env python3
"""Checks for cgroup-io-export: departed-cgroup folding and the state journal.

Run it by hand, from anywhere, with no dependencies:

    python3 playbooks/files/devvm/cgroup-io-export-test.py

The exporter accumulates per-cgroup IO across cgroup lifetimes, so it keeps a
path in its state after the cgroup itself is gone. Left alone that grows for
ever: measured on the devvm 2026-09-15, 131 known paths against 77 live, the
extra ones being docker.slice/docker-<64 hex>.scope, one per container ever
run. Folding those into a per-parent bucket keeps the accumulated bytes while
bounding the series count, and these checks pin that behaviour down.

The state also has to survive between runs without being rewritten whole every
30 s (1.1 MB a run, ~3.2 GB a day, measured 2026-12-10), and the exported
counters must never step backwards, since Prometheus reads any drop as a
counter reset.
"""
import glob
import importlib.util
import json
import os
import sys
import tempfile

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "cgroup-io-export")


def load():
    mod = importlib.util.module_from_spec(
        importlib.util.spec_from_loader("cgroup_io_export", None))
    with open(SCRIPT) as fh:
        exec(compile(fh.read(), SCRIPT, "exec"), mod.__dict__)
    return mod


def counters(rbytes, wbytes, rios, wios):
    return {"rbytes": rbytes, "wbytes": wbytes, "rios": rios, "wios": wios}


def check_fold(m):
    retain = m.RETAIN_DEAD_SECONDS
    gone = "docker.slice/docker-" + "a" * 64 + ".scope"
    also_gone = "docker.slice/docker-" + "b" * 64 + ".scope"
    alive = "user.slice/user-1000.slice"

    total = {gone: counters(10, 20, 1, 2), alive: counters(1, 1, 1, 1)}
    seen = {alive: {}, "docker.slice": {}}
    gone_since = {}

    m.fold_departed(total, seen, gone_since, 100.0)
    assert gone in total, "a cgroup missed for the first time must survive"
    assert gone_since[gone] == 100.0, "its retention clock must start"

    m.fold_departed(total, seen, gone_since, 100.0 + retain)
    assert gone in total, "it must survive the whole retention window"

    m.fold_departed(total, seen, gone_since, 100.0 + retain + 1)
    assert gone not in total, "past the window the path must go"
    assert gone not in gone_since, "and its clock with it"
    assert total["docker.slice/(departed)"] == counters(10, 20, 1, 2), \
        "its counters must land in the parent's bucket intact"
    assert total[alive] == counters(1, 1, 1, 1), "a live cgroup is untouched"

    total[also_gone] = counters(5, 7, 3, 4)
    m.fold_departed(total, seen, gone_since, 200.0)
    m.fold_departed(total, seen, gone_since, 200.0 + retain + 1)
    assert total["docker.slice/(departed)"] == counters(15, 27, 4, 6), \
        "a second departure adds to the same bucket"
    assert [k for k in total if "docker" in k] == ["docker.slice/(departed)"], \
        "one bucket per parent, however many containers came and went"

    before = dict(total["docker.slice/(departed)"])
    m.fold_departed(total, seen, gone_since, 1e9)
    assert total["docker.slice/(departed)"] == before, \
        "the bucket must not fold into itself"
    assert "docker.slice/(departed)/(departed)" not in total

    total["strays.scope"] = counters(3, 4, 5, 6)
    m.fold_departed(total, seen, gone_since, 1e9)
    m.fold_departed(total, seen, gone_since, 1e9 + retain + 1)
    assert total["(departed)"] == counters(3, 4, 5, 6), \
        "a top-level cgroup folds to the root bucket"

    blink = "system.slice/blink.service"
    total[blink] = counters(1, 1, 1, 1)
    m.fold_departed(total, seen, gone_since, 2e9)
    assert blink in gone_since
    m.fold_departed(total, dict(seen, **{blink: {}}), gone_since, 2e9 + 30)
    assert blink not in gone_since, "a cgroup that comes back stops its clock"

    assert gone_since == {}, "gone_since holds pending folds and nothing else"


def summed(total):
    return {key: sum(acc.get(key, 0) for acc in total.values())
            for key in ("rbytes", "wbytes", "rios", "wios")}


def check_nested_fold(m):
    """A container that ran its own cgroup tree (kind, kubelet) leaves
    buckets under paths that are themselves gone. Measured on the devvm
    2026-12-10: 3,798 of 3,999 tracked paths were such buckets, kept for ever
    because a bucket never folded. They must end in the bucket of the
    nearest ancestor still tracked, with every byte kept."""
    retain = m.RETAIN_DEAD_SECONDS
    scope = "docker.slice/docker-" + "c" * 64 + ".scope"
    pods = scope + "/kubelet.slice/kubelet-kubepods.slice"
    live = {"docker.slice": {}, "user.slice": {}}

    # The state the old code left behind: the scope and everything under it
    # long gone, buckets stranded at several depths.
    total = {
        "docker.slice": counters(100, 100, 100, 100),
        "docker.slice/(departed)": counters(1, 2, 3, 4),
        pods + "/(departed)": counters(10, 20, 30, 40),
        pods + "/kubelet-kubepods-burstable.slice/(departed)":
            counters(5, 6, 7, 8),
        "user.slice": counters(1, 1, 1, 1),
    }
    before = summed(total)
    gone_since = {}
    m.fold_departed(total, live, gone_since, 1000.0)
    assert summed(total) == before, "folding moves bytes, never drops them"
    assert sorted(total) == ["docker.slice", "docker.slice/(departed)",
                             "user.slice"], \
        f"stranded buckets fold in one run: {sorted(total)}"
    assert total["docker.slice/(departed)"] == counters(16, 28, 40, 52)
    assert total["docker.slice"] == counters(100, 100, 100, 100), \
        "a live cgroup's own counter is untouched"
    assert gone_since == {}, "a bucket has no fold clock"

    # A dead child of a dead but still retained parent goes to the parent's
    # bucket, keeping the attribution while the parent is still shown. Once
    # the parent folds, that bucket follows it up on the next run.
    child = scope + "/init.scope"
    total[scope] = counters(7, 7, 7, 7)
    total[child] = counters(3, 3, 3, 3)
    before = summed(total)
    m.fold_departed(total, live, gone_since, 2000.0)
    m.fold_departed(total, live, gone_since, 2000.0 + retain + 1)
    assert summed(total) == before
    assert scope not in total and child not in total
    m.fold_departed(total, live, gone_since, 2000.0 + retain + 31)
    assert summed(total) == before
    assert sorted(total) == ["docker.slice", "docker.slice/(departed)",
                             "user.slice"], sorted(total)
    assert total["docker.slice/(departed)"] == counters(26, 38, 50, 62)

    # A bucket whose owner is gone but still retained waits for it, so a
    # user's service that comes back inside the window keeps its bucket.
    svc = "user.slice/user-1000.slice/user@1000.service"
    total[svc] = counters(1, 1, 1, 1)
    total[svc + "/(departed)"] = counters(2, 2, 2, 2)
    m.fold_departed(total, live, gone_since, 9000.0)
    assert svc + "/(departed)" in total, "the owner is still retained"
    m.fold_departed(total, dict(live, **{svc: {}}), gone_since, 9030.0)
    assert svc + "/(departed)" in total
    assert svc not in gone_since


def check_journal(m, d):
    path = os.path.join(d, "state.json")
    m.JOURNAL_COMPACT_BYTES = 4 << 20

    state, gen = m.load_state(path)
    assert state == {"last": {}, "total": {}, "gone_since": {}}, \
        "no state on disk starts empty"

    state["last"]["a"] = counters(1, 2, 3, 4)
    state["total"]["a"] = counters(1, 2, 3, 4)
    on_disk = m.empty_state()
    gen = m.persist(path, on_disk, state, gen)
    assert os.path.exists(path), "the first save writes a snapshot"
    assert m.load_state(path)[0] == state

    on_disk = m.load_state(path)[0]
    gen2 = m.persist(path, on_disk, state, gen)
    assert gen2 == gen
    assert glob.glob(path + ".journal.*") == [], \
        "an unchanged state writes nothing"

    # Many idle cgroups, one busy one: only the busy one is appended.
    for i in range(500):
        state["last"][f"idle{i}"] = counters(i, i, i, i)
        state["total"][f"idle{i}"] = counters(i, i, i, i)
    gen = m.persist(path, m.load_state(path)[0], state, gen)
    on_disk = m.load_state(path)[0]
    state["last"]["a"] = counters(1, 9, 3, 5)
    state["total"]["a"] = counters(1, 9, 3, 5)
    gen = m.persist(path, on_disk, state, gen)
    jp = m.journal_path(path, gen)
    if os.path.exists(jp):
        before = os.path.getsize(jp)
    else:
        before = 0
    on_disk = m.load_state(path)[0]
    state["last"]["a"] = counters(1, 10, 3, 6)
    state["total"]["a"] = counters(1, 10, 3, 6)
    gen = m.persist(path, on_disk, state, gen)
    grew = os.path.getsize(m.journal_path(path, gen)) - before
    assert 0 < grew < 300, f"one changed cgroup appends one small record ({grew} B)"
    assert m.load_state(path)[0] == state, "snapshot plus journal replays"

    # Deletions replay too.
    on_disk = m.load_state(path)[0]
    del state["last"]["idle0"]
    state["gone_since"]["idle0"] = 123.0
    gen = m.persist(path, on_disk, state, gen)
    assert m.load_state(path)[0] == state, "a removed key stays removed"

    # A run killed mid-append leaves a partial line; it is skipped.
    with open(m.journal_path(path, gen), "a") as fh:
        fh.write('\n{"total": {"a": {"rbytes": 99')
    assert m.load_state(path)[0] == state, "a torn record is ignored"
    on_disk = m.load_state(path)[0]
    state["total"]["a"] = counters(1, 11, 3, 7)
    gen = m.persist(path, on_disk, state, gen)
    assert m.load_state(path)[0] == state, \
        "the record after a torn one still replays"

    # Past the threshold the journal folds into a new snapshot.
    m.JOURNAL_COMPACT_BYTES = 1
    old_journal = m.journal_path(path, gen)
    on_disk = m.load_state(path)[0]
    state["total"]["a"] = counters(1, 12, 3, 8)
    gen3 = m.persist(path, on_disk, state, gen)
    assert gen3 == gen + 1, "compaction starts a new journal generation"
    assert not os.path.exists(old_journal), "and removes the old journal"
    assert m.load_state(path) == (state, gen3)

    # A journal of an older generation (crash between the snapshot rename
    # and the journal removal) must not replay over the newer snapshot.
    with open(old_journal, "w") as fh:
        fh.write('\n{"total": {"a": {"rbytes": 0, "wbytes": 0}}}')
    assert m.load_state(path) == (state, gen3), "a stale journal is ignored"
    m.JOURNAL_COMPACT_BYTES = 4 << 20


def check_old_format(m, d):
    """The snapshot written before the journal existed still loads."""
    path = os.path.join(d, "old.json")
    with open(path, "w") as fh:
        json.dump({"last": {"live": counters(1, 1, 1, 1)},
                   "total": {"live": counters(5, 5, 5, 5),
                             "dead": counters(7, 7, 7, 7)},
                   "seen_at": {"live": 10.0, "dead": 5.0}}, fh)
    state, gen = m.load_state(path)
    assert gen == 0
    assert state["total"]["dead"] == counters(7, 7, 7, 7)
    assert state["gone_since"] == {"dead": 5.0}, \
        "seen_at of a departed path becomes its retention clock"


def check_main(m, d):
    """Two runs, each in a fresh process, against a fake cgroup tree."""
    root = os.path.join(d, "cg")
    dev = m.root_device()

    def write_stat(rel, wbytes):
        p = os.path.join(root, rel) if rel != "/" else root
        os.makedirs(p, exist_ok=True)
        with open(os.path.join(p, "io.stat"), "w") as fh:
            fh.write(f"{dev} rbytes=0 wbytes={wbytes} rios=0 wios=1\n")

    def run():
        mm = load()
        mm.CGROUP_ROOT = root
        mm.STATE_PATH = os.path.join(d, "main-state.json")
        mm.OUT_PATH = os.path.join(d, "out", "cgroup_io.prom")
        mm.main()
        with open(mm.OUT_PATH) as fh:
            return fh.read()

    def written(text, cgroup):
        for line in text.splitlines():
            if line.startswith("cgroup_io_written_bytes_total{" +
                               f'cgroup="{cgroup}"'):
                return int(line.rsplit(" ", 1)[1])
        return None

    big = m.MIN_BYTES
    write_stat("/", big)
    write_stat("system.slice", big)
    write_stat("system.slice/idle.service", big)
    first = run()
    assert written(first, "system.slice") == big

    write_stat("system.slice", big + 1000)
    second = run()
    assert written(second, "system.slice") == big + 1000, \
        "the counter carries across runs through the journal"
    assert written(second, "system.slice/idle.service") == big

    # A reboot resets io.stat; the exported total keeps climbing.
    write_stat("system.slice", 500)
    third = run()
    assert written(third, "system.slice") == big + 1500, \
        "a counter that went backwards is a new cgroup, never a reset"


def main():
    m = load()
    check_fold(m)
    check_nested_fold(m)
    with tempfile.TemporaryDirectory() as d:
        check_journal(m, d)
        check_old_format(m, d)
        check_main(m, d)
    print("ok")


if __name__ == "__main__":
    sys.exit(main())
