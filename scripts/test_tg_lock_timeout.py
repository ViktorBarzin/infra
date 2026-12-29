#!/usr/bin/env python3
"""Tests for scripts/tg lock-timeout injection.

scripts/tg wraps terragrunt. Tier-1 stacks rely on terraform's pg-backend
state lock; without -lock-timeout an apply fails instantly ("Error acquiring
the state lock") whenever anything else holds the lock — a Woodpecker-killed
run whose PG advisory lock has not been reaped yet, a concurrent local apply,
or the daily drift `plan`. This was the single largest cause of infra CI
failures. These tests pin that tg injects -lock-timeout for state-locking
verbs (and still preserves -auto-approve for non-interactive applies), so a
contended lock waits rather than fails.

Hermetic: a stub `terragrunt` on PATH records the args tg forwards; PG_CONN_STR
is pre-set so the Tier-1 Vault credential fetch is skipped (no network/Vault).
A stub `tofu` satisfies tg's OpenTofu check (ADR-0046). A stub `vault` logs
every call and answers the maintenance marker as set. By default a stub
scripts/maintenance-gate.py logs how tg calls it and passes; the gate tests
copy the real gate instead (spec 005 gate.window-wide).
"""
import os
import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPTS_DIR = Path(__file__).resolve().parent
TG = SCRIPTS_DIR / "tg"
# Every pre-flight check tg runs before a plan or apply.
CHECKS = sorted(SCRIPTS_DIR.glob("check-*.py"))
GATE = SCRIPTS_DIR / "maintenance-gate.py"

# Stands in for scripts/maintenance-gate.py: logs its arguments and passes.
STUB_GATE = """\
#!/usr/bin/env bash
echo "$*" >> "{log}"
exit 0
"""


def _setup(tmp_path, stack_name="faketest", real_gate=False, marker="set"):
    """Build an isolated fake repo with a copy of scripts/tg and stub tools.

    real_gate copies scripts/maintenance-gate.py; otherwise a stub gate logs
    its arguments to tmp/gate_calls.txt and passes. marker is what the stub
    vault answers for secret/maintenance: "set", or "denied" for a token
    without read on it.
    """
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    for src in [TG, *CHECKS]:
        shutil.copy(src, repo / "scripts" / src.name)
        os.chmod(repo / "scripts" / src.name, 0o755)
    gate = repo / "scripts" / GATE.name
    if real_gate:
        shutil.copy(GATE, gate)
    else:
        gate.write_text(STUB_GATE.format(log=tmp_path / "gate_calls.txt"))
    os.chmod(gate, 0o755)

    # "faketest" is NOT in TIER0_STACKS; no ingress auth lines.
    stack = repo / "stacks" / stack_name
    stack.mkdir(parents=True)
    (stack / "terragrunt.hcl").write_text("# fake\n")
    (stack / "main.tf").write_text("# no ingress_factory auth lines here\n")
    # check-allowed-groups.py reads the forward-auth map.
    (repo / "stacks" / "authentik").mkdir(exist_ok=True)
    (repo / "stacks" / "authentik" / "forward-auth-apps.json").write_text("{}\n")

    # Stub terragrunt: append every forwarded arg (one per line) to a capture
    # file, and record the env that OpenTofu would see.
    bindir = tmp_path / "bin"
    bindir.mkdir()
    capture = tmp_path / "tg_args.txt"
    stub = bindir / "terragrunt"
    stub.write_text(
        "#!/usr/bin/env bash\n"
        f'for a in "$@"; do echo "$a" >> "{capture}"; done\n'
        f'echo "TG_TF_PATH=$TG_TF_PATH" >> "{tmp_path}/tg_env.txt"\n'
        f'echo "TF_ENCRYPTION=${{TF_ENCRYPTION:-}}" >> "{tmp_path}/tg_env.txt"\n'
        f'echo "TOFU_TIER0_PASSPHRASE=${{TOFU_TIER0_PASSPHRASE:-}}" >> "{tmp_path}/tg_env.txt"\n'
        "exit 0\n"
    )
    os.chmod(stub, 0o755)
    tofu = bindir / "tofu"
    tofu.write_text("#!/usr/bin/env bash\nexit 0\n")
    os.chmod(tofu, 0o755)
    # Stub vault: logs every call; the maintenance marker reads as `marker`.
    answer = {
        "set": 'echo \'{"data": {"data": {"active": "true"}}}\'',
        "denied": "echo 'Code: 403. Errors: * permission denied' >&2; exit 2",
    }[marker]
    vault = bindir / "vault"
    vault.write_text(
        "#!/usr/bin/env bash\n"
        f'echo "$*" >> "{tmp_path}/vault_calls.txt"\n'
        'case "$*" in\n'
        f"  *secret/maintenance) {answer} ;;\n"
        "  'token lookup') exit 0 ;;\n"
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    os.chmod(vault, 0o755)
    return repo, stack, bindir, capture


def _run(tmp_path, *tg_args, env_extra=None, stack_name="faketest", before=None):
    """Run a copy of scripts/tg in an isolated fake repo; return forwarded args."""
    repo, stack, bindir, capture = _setup(tmp_path, stack_name)
    if before:
        before(repo, stack, bindir)

    env = dict(os.environ)
    env["PATH"] = f"{bindir}:{env['PATH']}"
    env["PG_CONN_STR"] = "postgres://stub"  # skip the Tier-1 Vault cred fetch
    env["TF_PLUGIN_CACHE_DIR"] = str(tmp_path / "plugin-cache")
    if env_extra:
        env.update(env_extra)

    proc = subprocess.run(
        ["bash", str(repo / "scripts" / "tg"), *tg_args],
        cwd=str(stack),
        env=env,
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0, f"tg exited {proc.returncode}\nSTDERR:\n{proc.stderr}\nSTDOUT:\n{proc.stdout}"
    return capture.read_text().splitlines() if capture.exists() else []


def test_apply_non_interactive_has_lock_timeout_and_auto_approve(tmp_path):
    args = _run(tmp_path, "apply", "--non-interactive")
    assert "apply" in args
    assert "-auto-approve" in args, "non-interactive apply must keep -auto-approve"
    assert "-lock-timeout=5m" in args, "apply must wait for a contended state lock"


def test_plan_has_lock_timeout_but_not_auto_approve(tmp_path):
    args = _run(tmp_path, "plan")
    assert "plan" in args
    assert "-lock-timeout=5m" in args
    assert "-auto-approve" not in args, "plan must never get -auto-approve"


@pytest.mark.parametrize("verb", ["destroy", "refresh"])
def test_locking_verb_gets_lock_timeout(tmp_path, verb):
    args = _run(tmp_path, verb)
    assert "-lock-timeout=5m" in args, f"{verb} should carry -lock-timeout"


def test_non_locking_verb_has_no_lock_timeout(tmp_path):
    # validate does not take a state lock — must not carry -lock-timeout.
    args = _run(tmp_path, "validate")
    assert "validate" in args
    assert not any(a.startswith("-lock-timeout") for a in args)


def test_lock_timeout_is_env_overridable(tmp_path):
    args = _run(tmp_path, "plan", env_extra={"TG_LOCK_TIMEOUT": "2m"})
    assert "-lock-timeout=2m" in args


def _env(tmp_path):
    return (tmp_path / "tg_env.txt").read_text().splitlines()


def test_terragrunt_runs_opentofu(tmp_path):
    _run(tmp_path, "plan")
    assert "TG_TF_PATH=tofu" in _env(tmp_path)


def test_missing_tofu_fails_before_terragrunt(tmp_path):
    repo, stack, bindir, capture = _setup(tmp_path)
    (bindir / "tofu").unlink()
    env = dict(os.environ, PATH=f"{bindir}:/usr/bin:/bin", PG_CONN_STR="postgres://stub",
               TF_PLUGIN_CACHE_DIR=str(tmp_path / "pc"))
    proc = subprocess.run(["bash", str(repo / "scripts" / "tg"), "plan"], cwd=str(stack),
                          env=env, capture_output=True, text=True)
    assert proc.returncode != 0
    assert "tofu not found" in proc.stderr
    assert not capture.exists(), "terragrunt must not run without tofu"


def test_terraform_lockfile_is_replaced(tmp_path):
    def terraform_lock(repo, stack, bindir):
        (stack / ".terraform.lock.hcl").write_text(
            'provider "registry.terraform.io/hashicorp/vault" {\n  version = "5.13.0"\n}\n')
    args = _run(tmp_path, "plan", before=terraform_lock)
    stack = tmp_path / "repo" / "stacks" / "faketest"
    assert not (stack / ".terraform.lock.hcl").exists()
    # init -upgrade ran first, then the plan itself.
    assert args[:3] == ["init", "-upgrade", "-input=false"]
    assert "plan" in args


def test_tier0_key_reaches_tofu_only_through_env(tmp_path):
    def fake_sync(repo, stack, bindir):
        sync = repo / "scripts" / "state-sync"
        sync.write_text("#!/usr/bin/env bash\nexit 0\n")
        os.chmod(sync, 0o755)
    secret = "kit-passphrase-0123456789"
    args = _run(tmp_path, "plan", stack_name="vault", before=fake_sync,
                env_extra={"TOFU_TIER0_PASSPHRASE": secret, "VAULT_TOKEN": ""})
    env = _env(tmp_path)
    enc = [l for l in env if l.startswith("TF_ENCRYPTION=")][0].split("=", 1)[1]
    import json
    assert json.loads(enc) == {"key_provider": {"pbkdf2": {"tier0": {"passphrase": secret}}}}
    assert "TOFU_TIER0_PASSPHRASE=" in env, "the raw passphrase var is unset before tofu runs"
    assert not any(secret in a for a in args), "the passphrase never goes on the command line"


def _old_backend(repo, stack, bindir):
    """A .terraform dir from before 2026-12-07, whose pg backend config held conn_str."""
    (stack / ".terraform").mkdir()
    (stack / ".terraform" / "terraform.tfstate").write_text(
        '{"backend": {"type": "pg", "config": {"conn_str": "postgres://u:p@h/db", "schema_name": "faketest"}}}\n')


def test_old_conn_str_backend_is_reinitialised_once(tmp_path):
    # ADR-0046: the backend config no longer carries conn_str (the pg backend
    # reads PG_CONN_STR), so a .terraform from before would fail every plan
    # with "Backend configuration changed". tg re-inits it with -reconfigure.
    args = _run(tmp_path, "plan", before=_old_backend)
    assert "-reconfigure" in args, "an old conn_str backend config must be re-initialised"
    assert args.index("init") < args.index("plan")


def test_current_backend_is_not_reinitialised(tmp_path):
    def current(repo, stack, bindir):
        (stack / ".terraform").mkdir()
        (stack / ".terraform" / "terraform.tfstate").write_text(
            '{"backend": {"type": "pg", "config": {"conn_str": null, "schema_name": "faketest"}}}\n')
    args = _run(tmp_path, "plan", before=current)
    assert "-reconfigure" not in args


def _service_account(tmp_path):
    """A fake projected service-account dir, as a pod has it."""
    sa = tmp_path / "sa"
    sa.mkdir()
    (sa / "token").write_text("sa-token-value-0123456789")
    (sa / "ca.crt").write_text("fake-ca\n")
    return sa


def test_pod_without_kubeconfig_gets_one_from_its_service_account(tmp_path):
    # The claude-agent-service pod has no <repo>/config, and terragrunt.hcl
    # points every kubernetes/helm provider at it. tg writes one that reads
    # the pod's own token and CA, so the file holds no secret.
    sa = _service_account(tmp_path)
    _run(tmp_path, "plan", env_extra={
        "KUBERNETES_SERVICE_HOST": "10.96.0.1", "KUBERNETES_SERVICE_PORT": "443",
        "TG_SERVICEACCOUNT_DIR": str(sa)})
    config = tmp_path / "repo" / "config"
    assert config.exists(), "tg must write <repo>/config inside a pod"
    assert config.stat().st_mode & 0o777 == 0o600
    text = config.read_text()
    assert "server: https://10.96.0.1:443" in text
    assert f"tokenFile: {sa}/token" in text
    assert f"certificate-authority: {sa}/ca.crt" in text
    assert "sa-token-value" not in text, "the token stays in its own file"


def test_existing_kubeconfig_is_left_alone(tmp_path):
    sa = _service_account(tmp_path)
    def own_config(repo, stack, bindir):
        (repo / "config").write_text("mine\n")
    _run(tmp_path, "plan", before=own_config, env_extra={
        "KUBERNETES_SERVICE_HOST": "10.96.0.1", "KUBERNETES_SERVICE_PORT": "443",
        "TG_SERVICEACCOUNT_DIR": str(sa)})
    assert (tmp_path / "repo" / "config").read_text() == "mine\n"


def test_no_kubeconfig_is_written_outside_a_pod(tmp_path):
    sa = _service_account(tmp_path)
    env = {"TG_SERVICEACCOUNT_DIR": str(sa)}
    saved = os.environ.pop("KUBERNETES_SERVICE_HOST", None)
    try:
        _run(tmp_path, "plan", env_extra=env)
    finally:
        if saved is not None:
            os.environ["KUBERNETES_SERVICE_HOST"] = saved
    assert not (tmp_path / "repo" / "config").exists()


def _vault_calls(tmp_path):
    log = tmp_path / "vault_calls.txt"
    return log.read_text().splitlines() if log.exists() else []


def _gate_calls(tmp_path):
    log = tmp_path / "gate_calls.txt"
    return log.read_text().splitlines() if log.exists() else []


def test_plan_asks_the_gate_for_its_stack(tmp_path):
    """gate.window-wide: tg hands the gate the stack it is about to plan."""
    args = _run(tmp_path, "plan")
    assert "plan" in args
    assert _gate_calls(tmp_path) == ["stack faketest"]


@pytest.mark.parametrize("stack_name", ["faketest", "cloudflared"])
@pytest.mark.parametrize("verb", ["plan", "apply", "destroy", "refresh", "import", "state"])
def test_any_stack_refused_while_marker_set(tmp_path, stack_name, verb):
    """gate.window-wide (US4 scenario 1): tg refuses every stack's state verbs before
    terragrunt runs while the maintenance marker is set."""
    repo, stack, bindir, capture = _setup(tmp_path, stack_name, real_gate=True)
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}", PG_CONN_STR="postgres://stub",
               TF_PLUGIN_CACHE_DIR=str(tmp_path / "pc"))
    proc = subprocess.run(["bash", str(repo / "scripts" / "tg"), verb], cwd=str(stack),
                          env=env, capture_output=True, text=True)
    assert proc.returncode != 0, proc.stderr
    assert "maintenance-gate: refused stack" in proc.stderr
    assert "secret/maintenance" in _vault_calls(tmp_path)[0]
    assert not capture.exists(), "terragrunt must not run while the marker is set"


def test_refusal_for_an_unreadable_marker_does_not_claim_a_window(tmp_path):
    """gate.window-wide (US4 scenario 2): when the token cannot read the marker,
    tg's own line must not say the stack is held, which reads as an open window."""
    repo, stack, bindir, capture = _setup(tmp_path, real_gate=True, marker="denied")
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}", PG_CONN_STR="postgres://stub",
               TF_PLUGIN_CACHE_DIR=str(tmp_path / "pc"))
    proc = subprocess.run(["bash", str(repo / "scripts" / "tg"), "plan"], cwd=str(stack),
                          env=env, capture_output=True, text=True)
    assert proc.returncode != 0, proc.stderr
    assert "cannot read secret/maintenance" in proc.stderr
    assert "held by" not in proc.stderr
    assert "refused by the maintenance gate" in proc.stderr
    assert not capture.exists()


@pytest.mark.parametrize("verb", ["init", "validate", "fmt"])
def test_stateless_verbs_are_not_gated(tmp_path, verb):
    """gate.window-wide: init, validate and fmt touch no state, so tg does not call the gate."""
    args = _run(tmp_path, verb)
    assert verb in args
    assert _gate_calls(tmp_path) == []


# ── Tier-0 Vault advisory lock: CI waits for it (TG_VAULT_LOCK_WAIT) ──
# Tier-0 stacks keep their state in git, and a person applying one holds
# secret/locks/<stack> in Vault. CI sets TG_VAULT_LOCK_WAIT, so a CI apply
# waits up to that many seconds for the lock to clear instead of failing (or,
# before 2026-12-26, never looking at it: tg only checked the lock with
# VAULT_TOKEN set, which CI never exports). CI reads the lock and does not take
# it: the ci policy has no write on secret/locks. A person's run is unchanged.

def _tier0_apply(tmp_path, held_polls, env_extra):
    """Apply the Tier-0 stack `vault` in a fake git repo. The stub vault reports
    secret/locks/vault as held by a person for the first `held_polls` reads."""
    calls = tmp_path / "vault_calls.txt"
    counter = tmp_path / "lock_reads"

    def tier0_repo(repo, stack, bindir):
        sync = repo / "scripts" / "state-sync"
        sync.write_text("#!/usr/bin/env bash\nexit 0\n")
        os.chmod(sync, 0o755)
        (repo / "state" / "stacks" / "vault").mkdir(parents=True)
        (repo / "state" / "stacks" / "vault" / "terraform.tfstate.tofu").write_text("{}\n")
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        vault = bindir / "vault"
        vault.write_text(
            "#!/usr/bin/env bash\n"
            f'echo "$*" >> "{calls}"\n'
            'case "$*" in\n'
            "  *secret/maintenance) echo '{\"data\": {\"data\": {\"active\": \"true\"}}}' ;;\n"
            "  'kv get -format=json secret/locks/vault')\n"
            f'    n=$(cat "{counter}" 2>/dev/null || echo 0); echo $((n + 1)) > "{counter}"\n'
            f'    if [ "$n" -lt {held_polls} ]; then\n'
            '      echo "{\\"data\\": {\\"data\\": {\\"locked\\": \\"true\\", \\"holder\\": \\"pid=1,host=devvm,user=wizard\\", \\"acquired\\": \\"$(date +%s)\\"}}}"\n'
            "    else exit 2; fi ;;\n"
            "  'kv put'*) exit 0 ;;\n"
            "  'kv delete'*) exit 0 ;;\n"
            "  *) exit 1 ;;\n"
            "esac\n"
        )
        os.chmod(vault, 0o755)

    repo, stack, bindir, capture = _setup(tmp_path, "vault")
    tier0_repo(repo, stack, bindir)
    home = tmp_path / "home"
    home.mkdir()
    (home / ".vault-token").write_text("ci-token")
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}", HOME=str(home),
               TF_PLUGIN_CACHE_DIR=str(tmp_path / "pc"), TOFU_TIER0_PASSPHRASE="p",
               GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@x", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@x")
    env.pop("VAULT_TOKEN", None)
    env.update(env_extra)
    proc = subprocess.run(["bash", str(repo / "scripts" / "tg"), "apply", "--non-interactive"],
                          cwd=str(stack), env=env, capture_output=True, text=True)
    vault_calls = calls.read_text().splitlines() if calls.exists() else []
    return proc, capture.exists(), vault_calls


def test_ci_waits_for_a_tier0_lock_then_applies(tmp_path):
    proc, applied, calls = _tier0_apply(tmp_path, held_polls=2,
                                        env_extra={"TG_VAULT_LOCK_WAIT": "30", "TG_VAULT_LOCK_POLL": "1"})
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert applied, "the apply runs once the lock clears"
    assert calls.count("kv get -format=json secret/locks/vault") == 3
    assert "waiting" in proc.stdout + proc.stderr
    assert not any(c.startswith("kv put secret/locks") for c in calls), "CI reads the lock and never takes it"


def test_ci_fails_when_the_tier0_lock_outlasts_the_wait(tmp_path):
    proc, applied, calls = _tier0_apply(tmp_path, held_polls=1000,
                                        env_extra={"TG_VAULT_LOCK_WAIT": "2", "TG_VAULT_LOCK_POLL": "1"})
    assert proc.returncode != 0
    assert "is locked by" in proc.stdout + proc.stderr, "the apply loops match this text"
    assert not applied, "no apply while a person holds the lock"
    assert calls.count("kv get -format=json secret/locks/vault") >= 2


def test_without_the_wait_ci_still_ignores_the_tier0_lock(tmp_path):
    proc, applied, calls = _tier0_apply(tmp_path, held_polls=1000, env_extra={})
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert applied
    assert not any("secret/locks" in c for c in calls), "unchanged: no VAULT_TOKEN, no wait, no lock"


def test_a_person_with_a_token_still_fails_at_once(tmp_path):
    proc, applied, calls = _tier0_apply(tmp_path, held_polls=1000, env_extra={"VAULT_TOKEN": "human"})
    assert proc.returncode != 0
    assert "is locked by" in proc.stdout + proc.stderr
    assert calls.count("kv get -format=json secret/locks/vault") == 1, "no wait for a person"
