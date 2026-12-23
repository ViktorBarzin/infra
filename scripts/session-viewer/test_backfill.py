"""Tests for backfill.py (spec 006: backfill.last-30-days, backfill.disk-limit,
backfill.no-duplicates, store.archive-unharmed US4.2).

Run: cd scripts/session-viewer && python3 -m pytest test_backfill.py
"""

import hashlib
import importlib.util
import io
import json
import os
import re
import urllib.parse

import backfill as bf

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
INGEST_UNIT = os.path.join(REPO, "playbooks", "files", "devvm", "claude-sessions-ingest.service")


def _load_session_viewer_client():
    """The provisioner's key writer, so where it writes and where the backfill reads cannot drift."""
    path = os.path.join(REPO, "scripts", "workstation", "session_viewer_client.py")
    spec = importlib.util.spec_from_file_location("session_viewer_client", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


svc = _load_session_viewer_client()
BASE = "https://langfuse-ingest.viktorbarzin.me"


class FakeSql:
    def __init__(self, claude=(), codex=()):
        self.claude, self.codex, self.queries = list(claude), list(codex), []

    def rows(self, query):
        self.queries.append(query)
        if "claude.codex_lines" in query:
            return self.codex
        if "claude.lines" in query:
            return self.claude
        raise AssertionError(f"unexpected query {query}")


class FakeHttp:
    """Preflight answers by URL; the count check answers by session id from `traces`."""

    def __init__(self, status=None, traces=None, check_status=None):
        self.status, self.calls = status or {}, []
        self.traces, self.check_status, self.json_calls = traces or {}, check_status or {}, []

    def get(self, url, auth=None):
        self.calls.append((url, auth))
        return self.status.get(url, 200)

    def get_json(self, url, auth=None):
        self.json_calls.append((url, auth))
        sid = _metrics_session(url)
        if sid in self.check_status:
            return self.check_status[sid], {"message": "no"}
        return 200, {"data": [{"count_count": str(self.traces.get(sid, 1))}]}


def _metrics_query(url):
    return json.loads(urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)["query"][0])


def _metrics_session(url):
    return next(f["value"] for f in _metrics_query(url)["filters"] if f["column"] == "sessionId")


class FakeRunner:
    def __init__(self, out=None, codes=None):
        self.calls, self.out, self.codes = [], out, codes or {}
        self.output_seen = []

    def run(self, argv, stdin, env):
        self.calls.append((argv, stdin, env))
        if self.out is not None:
            self.output_seen.append(self.out.getvalue())
        return self.codes.get(len(self.calls), 0)


class FakeRestorer:
    """The Session store's copy: writes the given files under the scratch home it is handed."""

    def __init__(self, files=None):
        self.files, self.calls = files or {}, []

    def restore(self, user, session_id, root):
        self.calls.append((user, session_id, root))
        rel = self.files.get((user, session_id))
        if rel is None:
            return False
        _transcript(os.path.join(root, rel), '{"type":"user","restored":true}\n')
        return True


def _claude_settings(home, pk="pk-lf-w", sk="sk-lf-w", user=None):
    """The user's keys as t3-provision-users writes them (session_viewer_client.apply)."""
    os.makedirs(os.path.join(home, ".claude"), exist_ok=True)
    with open(os.path.join(home, ".claude", "settings.json"), "w") as f:
        json.dump({"theme": "dark", "env": {"MCP_TIMEOUT": "1"}}, f)
    svc.apply(home, user or os.path.basename(home), BASE, svc.Keys(pk, sk))


def _claude_keyfile(home):
    return os.path.join(home, ".claude", "langfuse.json")


def _codex_config(home, pk="pk-lf-w", sk="sk-lf-w", enabled=True):
    os.makedirs(os.path.join(home, ".codex"), exist_ok=True)
    with open(os.path.join(home, ".codex", "langfuse.json"), "w") as f:
        json.dump({"enabled": enabled, "public_key": pk, "secret_key": sk, "base_url": BASE}, f)


def _transcript(path, text='{"type":"user"}\n'):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    return path


def _claude_row(user, sid, file, last="2026-12-20 10:00:00.000", turns=1):
    return {"os_user": user, "session_id": sid, "file": file, "first_ts": "2026-12-01 09:00:00.000", "last_ts": last,
            "turns": turns}


def _codex_row(user, sid, path, last="2026-12-20 10:00:00.000", turns=1):
    return {"os_user": user, "session_id": sid, "path": path, "first_ts": "2026-12-01 09:00:00.000", "last_ts": last,
            "turns": str(turns)}


def _world(tmp_path):
    """wizard: Claude Code and Codex on; emo: Claude Code only; ivanpetrov: nothing."""
    homes = {u: str(tmp_path / u) for u in ("wizard", "emo", "ivanpetrov")}
    for h in homes.values():
        os.makedirs(h)
    _claude_settings(homes["wizard"])
    _codex_config(homes["wizard"])
    _claude_settings(homes["emo"], pk="pk-lf-e", sk="sk-lf-e")
    w1 = _transcript(os.path.join(homes["wizard"], ".claude/projects/-home-wizard/w1.jsonl"))
    e1 = _transcript(os.path.join(homes["emo"], ".claude/projects/-home-emo/e1.jsonl"))
    i1 = _transcript(os.path.join(homes["ivanpetrov"], ".claude/projects/-home-ivanpetrov/i1.jsonl"))
    cx = ".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-c1.jsonl"
    _transcript(os.path.join(homes["wizard"], cx))
    sql = FakeSql(
        claude=[
            _claude_row("wizard", "w1", w1, last="2026-12-20 10:00:00.000"),
            _claude_row("emo", "e1", e1, last="2026-12-19 10:00:00.000"),
            _claude_row("ivanpetrov", "i1", i1),
        ],
        codex=[_codex_row("wizard", "c1", cx, last="2026-12-21 10:00:00.000")],
    )
    return homes, sql


def _main(args, homes, sql, http=None, runner=None, out=None, restorer=None):
    out = out if out is not None else io.StringIO()
    http = http if http is not None else FakeHttp()
    runner = runner if runner is not None else FakeRunner()
    restorer = restorer if restorer is not None else FakeRestorer()
    code = bf.main(args, bf.Deps(sql=sql, http=http, runner=runner, home_of=homes.__getitem__, out=out,
                                 restorer=restorer))
    return code, out.getvalue(), http, runner


def _payloads(runner):
    return [json.loads(stdin) for _, stdin, _ in runner.calls]


def test_backfill_last_30_days_replays_main_sessions_of_configured_users(tmp_path):
    homes, sql = _world(tmp_path)
    code, out, _, runner = _main([], homes, sql)
    assert code == 0
    assert all("INTERVAL 30 DAY" in q for q in sql.queries)
    claude_q = next(q for q in sql.queries if "claude.codex_lines" not in q)
    assert "agent_id = ''" in claude_q
    # Oldest activity first; ivanpetrov has no Langfuse settings, so nothing of his is sent.
    assert _payloads(runner) == [
        {"session_id": "e1", "transcript_path": os.path.join(homes["emo"], ".claude/projects/-home-emo/e1.jsonl"),
         "hook_event_name": "SessionEnd"},
        {"session_id": "w1", "transcript_path": os.path.join(homes["wizard"], ".claude/projects/-home-wizard/w1.jsonl"),
         "hook_event_name": "SessionEnd"},
        {"transcript_path": os.path.join(homes["wizard"], ".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-c1.jsonl")},
    ]
    assert "ivanpetrov" in out and "no Langfuse settings" in out


def test_backfill_last_30_days_days_and_user_flags(tmp_path):
    homes, sql = _world(tmp_path)
    code, _, http, runner = _main(["--days", "7", "--user", "emo"], homes, sql)
    assert code == 0
    assert all("INTERVAL 7 DAY" in q for q in sql.queries)
    assert [p["session_id"] for p in _payloads(runner)] == ["e1"]
    assert all(auth in (None, ("pk-lf-e", "sk-lf-e")) for _, auth in http.calls)


def test_backfill_last_30_days_never_sends_without_a_base_url(tmp_path):
    # The Claude plugin falls back to cloud.langfuse.com when LANGFUSE_BASE_URL is unset.
    homes, sql = _world(tmp_path)
    with open(_claude_keyfile(homes["emo"])) as f:
        cfg = json.load(f)
    del cfg["base_url"]
    with open(_claude_keyfile(homes["emo"]), "w") as f:
        json.dump(cfg, f)
    _, out, http, runner = _main([], homes, sql)
    assert "e1" not in [p.get("session_id") for p in _payloads(runner)]
    assert all("cloud.langfuse.com" not in url for url, _ in http.calls)
    assert "emo" in out


def test_backfill_last_30_days_codex_needs_enabled_config(tmp_path):
    homes, sql = _world(tmp_path)
    _codex_config(homes["wizard"], enabled=False)
    _, _, _, runner = _main([], homes, sql)
    assert all("session_id" in p for p in _payloads(runner))


def test_backfill_last_30_days_codex_path_outside_home_is_skipped(tmp_path):
    homes, sql = _world(tmp_path)
    sql.codex = [_codex_row("wizard", "c2", "../emo/.codex/sessions/x.jsonl")]
    _, out, _, runner = _main([], homes, sql)
    assert all("session_id" in p for p in _payloads(runner))
    assert "c2" in out


def test_backfill_disk_limit_replays_as_the_user_under_the_ingest_io_limit(tmp_path):
    homes, sql = _world(tmp_path)
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    with open(INGEST_UNIT) as f:
        unit = f.read()
    io_limit = re.search(r"^IOReadIOPSMax=(.+)$", unit, re.M).group(1)
    nice = re.search(r"^Nice=(.+)$", unit, re.M).group(1)
    claude_argv, codex_argv = runner.calls[0][0], runner.calls[1][0]
    for argv in (claude_argv, codex_argv):
        assert argv[0] == "systemd-run"
        for flag in ("--uid=wizard", "--wait", "--pipe", "--collect", f"IOReadIOPSMax={io_limit}", f"Nice={nice}"):
            assert flag in argv
        assert f"--working-directory={homes['wizard']}" in argv
    assert "/opt/langfuse/claude-observability-plugin/hooks/langfuse_hook.py" in " ".join(claude_argv)
    assert codex_argv[-2:] == ["node", "/opt/langfuse/codex-observability-plugin/dist/index.mjs"]


def test_backfill_disk_limit_secret_keys_stay_off_the_command_line(tmp_path):
    homes, sql = _world(tmp_path)
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    argv, _, env = runner.calls[0]
    assert not any("sk-lf-w" in a or "pk-lf-w" in a for a in argv)
    assert "--setenv=LANGFUSE_SECRET_KEY" in argv and env["LANGFUSE_SECRET_KEY"] == "sk-lf-w"
    assert "MCP_TIMEOUT" not in env


def test_backfill_disk_limit_missing_transcript_is_logged_and_skipped(tmp_path):
    homes, sql = _world(tmp_path)
    os.remove(os.path.join(homes["emo"], ".claude/projects/-home-emo/e1.jsonl"))
    code, out, _, runner = _main([], homes, sql)
    assert code == 0
    assert [p.get("session_id") for p in _payloads(runner)] == ["w1", None]
    assert "e1" in out and "missing" in out


def test_backfill_last_30_days_replays_a_deleted_transcript_from_the_store(tmp_path):
    # 103 of 1,790 sessions in the first run had their transcripts deleted from
    # disk; the store still holds them. The copy goes outside what the hourly
    # ingest ships, and stays, so a rerun finds it and the plugin's own records.
    homes, sql = _world(tmp_path)
    os.remove(os.path.join(homes["emo"], ".claude/projects/-home-emo/e1.jsonl"))
    os.remove(os.path.join(homes["wizard"], ".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-c1.jsonl"))
    restorer = FakeRestorer({("emo", "e1"): ".claude/projects/-home-emo/e1.jsonl",
                             ("wizard", "c1"): ".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-c1.jsonl"})
    code, out, _, runner = _main([], homes, sql, restorer=restorer)
    emo_root = os.path.join(homes["emo"], ".cache", "langfuse-backfill")
    wiz_root = os.path.join(homes["wizard"], ".cache", "langfuse-backfill")
    assert code == 0
    assert restorer.calls == [("emo", "e1", emo_root), ("wizard", "c1", wiz_root)]
    assert [p["transcript_path"] for p in _payloads(runner)] == [
        os.path.join(emo_root, ".claude/projects/-home-emo/e1.jsonl"),
        os.path.join(homes["wizard"], ".claude/projects/-home-wizard/w1.jsonl"),
        os.path.join(wiz_root, ".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-c1.jsonl")]
    assert "0 transcripts missing" in out and "skip, transcript missing" not in out

    _, out, _, again = _main([], homes, sql, restorer=restorer, http=FakeHttp(traces={"e1": 0}))
    assert len(restorer.calls) == 2
    assert again.calls == runner.calls
    restored = os.path.join(emo_root, ".claude/projects/-home-emo/e1.jsonl")
    assert hashlib.sha256(f"e1::{restored}".encode()).hexdigest() in out


def test_backfill_disk_limit_failed_replay_continues_and_exits_nonzero(tmp_path):
    homes, sql = _world(tmp_path)
    code, out, _, runner = _main([], homes, sql, runner=FakeRunner(codes={1: 1}))
    assert len(runner.calls) == 3
    assert code != 0
    assert "e1" in out


def test_backfill_no_duplicates_one_transcript_per_claude_session(tmp_path):
    # Claude Code copies a session's transcript when it is resumed from another
    # directory; both copies hold the same turns, so replay only the newer one.
    homes, sql = _world(tmp_path)
    old = _transcript(os.path.join(homes["wizard"], ".claude/projects/-home-wizard-a/w1.jsonl"))
    sql.claude.append(_claude_row("wizard", "w1", old, last="2026-12-02 10:00:00.000"))
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    paths = [p["transcript_path"] for p in _payloads(runner) if "session_id" in p]
    assert paths == [os.path.join(homes["wizard"], ".claude/projects/-home-wizard/w1.jsonl")]


def test_backfill_no_duplicates_codex_lists_main_threads_only(tmp_path):
    # A parent rollout's replay nests its subagent threads; replaying them alone too would add them twice.
    homes, sql = _world(tmp_path)
    _main(["--dry-run"], homes, sql)
    codex_q = next(q for q in sql.queries if "claude.codex_lines" in q)
    assert "max(parent_session) = ''" in codex_q


def test_backfill_no_duplicates_rerun_leaves_plugin_state_alone(tmp_path):
    homes, sql = _world(tmp_path)
    state = _transcript(os.path.join(homes["wizard"], ".claude/state/langfuse_state.json"), '{"s": 1}')
    sidecar = _transcript(
        os.path.join(homes["wizard"], ".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-c1.jsonl.langfuse"), "t1\n")
    first = _main([], homes, sql)[3]
    second = _main([], homes, sql)[3]
    assert first.calls == second.calls
    assert open(state).read() == '{"s": 1}' and open(sidecar).read() == "t1\n"


def test_store_archive_unharmed_rebuild_counts_before_sending(tmp_path):
    homes, sql = _world(tmp_path)
    out = io.StringIO()
    runner = FakeRunner(out=out)
    _main([], homes, sql, runner=runner, out=out)
    assert re.search(r"3 sessions to replay", runner.output_seen[0])


def test_backfill_preflight_health_and_one_project_call_per_key(tmp_path):
    homes, sql = _world(tmp_path)
    _, _, http, runner = _main([], homes, sql)
    assert http.calls == [
        (f"{BASE}/api/public/health", None),
        (f"{BASE}/api/public/projects", ("pk-lf-e", "sk-lf-e")),
        (f"{BASE}/api/public/projects", ("pk-lf-w", "sk-lf-w")),
    ]
    assert len(runner.calls) == 3


def test_backfill_preflight_stops_at_first_auth_or_rate_limit(tmp_path):
    for status in (401, 403, 429):
        homes, sql = _world(tmp_path / str(status))
        http = FakeHttp({f"{BASE}/api/public/projects": status})
        code, out, http, runner = _main([], homes, sql, http=http)
        assert code != 0
        assert len(http.calls) == 2, status
        assert runner.calls == []
        assert str(status) in out


def test_backfill_preflight_stops_when_langfuse_is_down(tmp_path):
    homes, sql = _world(tmp_path)
    http = FakeHttp({f"{BASE}/api/public/health": 503})
    code, _, http, runner = _main([], homes, sql, http=http)
    assert code != 0 and len(http.calls) == 1 and runner.calls == []


def test_backfill_dry_run_counts_and_sends_nothing(tmp_path):
    homes, sql = _world(tmp_path)
    code, out, http, runner = _main(["--dry-run"], homes, sql)
    assert code == 0
    assert http.calls == [] and runner.calls == []
    assert "3 sessions to replay" in out
    assert "2 Claude Code" in out and "1 Codex" in out


def test_backfill_last_30_days_reads_session_store_rows():
    text = '{"os_user":"wizard","session_id":"a","file":"/x"}\n\n{"os_user":"emo","session_id":"b","file":"/y"}\n'
    assert bf.parse_json_each_row(text) == [
        {"os_user": "wizard", "session_id": "a", "file": "/x"},
        {"os_user": "emo", "session_id": "b", "file": "/y"},
    ]


# ----- Codex subagent walk and export loss -----

def test_backfill_disk_limit_skips_codex_rollout_outside_a_dated_sessions_folder(tmp_path):
    # The Codex plugin walks <rollout>/../../.. for subagent rollouts; for
    # ~/.codex/archived_sessions/x.jsonl that is /home, every user's files.
    homes, sql = _world(tmp_path)
    archived = ".codex/archived_sessions/rollout-2026-12-19T19-30-05-c2.jsonl"
    _transcript(os.path.join(homes["wizard"], archived))
    sql.codex.append(_codex_row("wizard", "c2", archived))
    code, out, _, runner = _main([], homes, sql)
    assert code == 0
    replayed = [p["transcript_path"] for p in _payloads(runner)]
    assert not any("archived_sessions" in p for p in replayed)
    assert len(replayed) == 3
    assert "c2" in out and "archived_sessions" in out


def test_backfill_disk_limit_one_replay_cannot_run_forever(tmp_path):
    homes, sql = _world(tmp_path)
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    for argv, _, _ in runner.calls:
        assert f"RuntimeMaxSec={bf.REPLAY_TIME_LIMIT_S}" in argv
        assert argv.index("--") > argv.index(f"RuntimeMaxSec={bf.REPLAY_TIME_LIMIT_S}")


def test_backfill_last_30_days_codex_replay_exit_code_reports_export_errors(tmp_path):
    # Without it the Codex plugin exits 0 on every error, so a failed export would log as sent.
    homes, sql = _world(tmp_path)
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    codex_argv = runner.calls[1][0]
    assert "--setenv=LANGFUSE_CODEX_FAIL_ON_ERROR=true" in codex_argv
    assert codex_argv.index("--setenv=LANGFUSE_CODEX_FAIL_ON_ERROR=true") < codex_argv.index("--")



def test_backfill_last_30_days_exit_zero_replay_is_not_called_sent(tmp_path):
    homes, sql = _world(tmp_path)
    _, out, _, _ = _main([], homes, sql)
    assert "handed to plugin" in out
    assert not re.search(r": ok$", out, re.M)


def test_outcome_complete_30_days_counts_viewer_traces_per_session_after_the_run(tmp_path):
    homes, sql = _world(tmp_path)
    sql.claude[0]["turns"] = 5   # w1: the viewer has 3 of 5 turns
    http = FakeHttp(traces={"w1": 3, "e1": 0, "c1": 2})
    code, out, http, runner = _main([], homes, sql, http=http)
    assert len(runner.calls) == 3
    # One count call per session, with the session owner's keys, on the v2 metrics API.
    assert sorted((_metrics_session(u), a) for u, a in http.json_calls) == [
        ("c1", ("pk-lf-w", "sk-lf-w")), ("e1", ("pk-lf-e", "sk-lf-e")), ("w1", ("pk-lf-w", "sk-lf-w"))]
    for url, _ in http.json_calls:
        assert url.startswith(f"{BASE}/api/public/v2/metrics?")
        q = _metrics_query(url)
        assert q["view"] == "observations"
        assert {"column": "isRootObservation", "operator": "=", "value": True, "type": "boolean"} in q["filters"]
        assert q["fromTimestamp"] <= "2026-12-01T09:00:00"
    e1_path = os.path.join(homes["emo"], ".claude/projects/-home-emo/e1.jsonl")
    assert re.search(r"emo Claude Code e1: missing from the viewer \(store 1 turns\)", out)
    assert hashlib.sha256(f"e1::{e1_path}".encode()).hexdigest() in out
    assert re.search(r"wizard Claude Code w1: short by 2 \(viewer 3, store 5\)", out)
    assert not re.search(r"^wizard Codex c1:", out, re.M)   # 2 traces for 1 store turn is not short
    assert re.search(r"check: 3 sessions, 1 missing, 1 short", out)
    assert code == 4


def test_outcome_complete_30_days_check_stops_at_first_auth_or_rate_limit(tmp_path):
    for status in (401, 403, 429):
        homes, sql = _world(tmp_path / str(status))
        http = FakeHttp(check_status={"e1": status})
        code, out, http, runner = _main([], homes, sql, http=http)
        assert code == 1, status
        assert len(http.json_calls) == 1
        assert str(status) in out


def test_outcome_complete_30_days_check_only_sends_nothing(tmp_path):
    # Ingestion lags the replay, so the count check can be run again on its own later.
    homes, sql = _world(tmp_path)
    code, out, http, runner = _main(["--check"], homes, sql)
    assert code == 0
    assert runner.calls == []
    assert len(http.calls) == 3 and len(http.json_calls) == 3
    assert "check: 3 sessions, 0 missing, 0 short" in out


def test_backfill_dry_run_names_the_count_check_requests(tmp_path):
    homes, sql = _world(tmp_path)
    _, out, http, _ = _main(["--dry-run"], homes, sql)
    assert http.json_calls == []
    assert "3 count requests" in out


# ----- Claude Code key file and replay env -----

def test_backfill_last_30_days_reads_claude_keys_where_the_provisioner_writes_them(tmp_path):
    # The keys live in ~/.claude/langfuse.json; settings.json env holds none.
    homes, sql = _world(tmp_path)
    with open(os.path.join(homes["wizard"], ".claude", "settings.json")) as f:
        assert not any(k.startswith("LANGFUSE_") for k in json.load(f)["env"])
    code, out, _, runner = _main(["--dry-run"], homes, sql)
    assert code == 0
    assert "2 Claude Code" in out
    assert not re.search(r"skip (wizard|emo): no Langfuse settings for Claude Code", out)


def test_backfill_last_30_days_claude_replay_env_matches_the_live_hook(tmp_path):
    homes, sql = _world(tmp_path)
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    argv, _, env = runner.calls[0]
    assert env == {
        "LANGFUSE_PUBLIC_KEY": "pk-lf-w",
        "LANGFUSE_SECRET_KEY": "sk-lf-w",
        "LANGFUSE_BASE_URL": BASE,
        "LANGFUSE_USER_ID": "wizard",
        "CC_LANGFUSE_CAPTURE_IMAGES": "false",
        # A replay emits a whole session at once; at the SDK's 2048-span queue a
        # 9,000-turn session dropped spans the plugin had already marked sent.
        "OTEL_BSP_MAX_QUEUE_SIZE": "1000000",
        # The live hook's 3 s, and the SDK's 5 s, timed out exporting batches of a
        # large session and dropped spans the plugin had already marked sent.
        "LANGFUSE_TIMEOUT": "60",
    }
    for k in env:
        assert f"--setenv={k}" in argv


def test_backfill_last_30_days_claude_replay_runs_the_hook_environment_isolated(tmp_path):
    homes, sql = _world(tmp_path)
    _, _, _, runner = _main(["--user", "wizard"], homes, sql)
    argv = runner.calls[0][0]
    assert argv[argv.index("--") + 1:] == [
        "/opt/langfuse/claude-hook-env/bin/python", "-I",
        "/usr/local/libexec/langfuse/claude-hook-runner.py",
        "/opt/langfuse/claude-observability-plugin/hooks/langfuse_hook.py"]
    path = next(a for a in argv if a.startswith("--setenv=PATH="))
    assert ".local/bin" not in path


def test_backfill_last_30_days_skips_a_claude_key_file_others_can_write(tmp_path):
    # The live hook refuses a group- or world-writable key file, so the backfill does too.
    homes, sql = _world(tmp_path)
    os.chmod(_claude_keyfile(homes["emo"]), 0o620)
    _, out, _, runner = _main([], homes, sql)
    assert "e1" not in [p.get("session_id") for p in _payloads(runner)]
    assert "skip emo: no Langfuse settings for Claude Code (1 sessions)" in out
