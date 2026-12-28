"""What playbooks/devvm.yml installs for the agent harnesses.

The tasks tagged agent-config install the org policy and the rendered hooks.
This test reads those tasks, evaluates their `when`, `loop`, `src`, `dest`
and `state` with Jinja2 the way Ansible would, and applies them to a fake
file tree: an empty box, and the box as the provisioner left it before
2026-12-19, with the policy and the hooks inside managed-settings.json and
requirements.toml. It then reads the tree the way each harness does:

  Claude Code  managed-settings.json, then managed-settings.d/*.json merged
               (hook lists combine), and /etc/claude-code/CLAUDE.md
  Codex        /etc/codex/hooks.json plus the hooks and policy of
               requirements.toml
  Pi           /etc/pi/org-policy.md

Each harness must get every hook of the manifest once and the org policy
once.
"""
import importlib.util
import json
import pathlib
import shlex
import subprocess
import tomllib

import jinja2
import pytest
import yaml

HERE = pathlib.Path(__file__).resolve().parent
WORKSTATION = HERE.parent
PLAYBOOK = WORKSTATION.parent.parent / "playbooks" / "devvm.yml"
POLICY = (WORKSTATION / "org-policy.md").read_text(encoding="utf-8")

_spec = importlib.util.spec_from_file_location("render", HERE / "render.py")
render = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(render)
MANIFEST = render.load_manifest(HERE / "hooks.json")

CLAUDE_DIR = "/etc/claude-code"
MODULES = {"ansible.builtin.copy", "ansible.builtin.file"}


def play():
    return yaml.safe_load(PLAYBOOK.read_text(encoding="utf-8"))[0]


def agent_tasks():
    """The agent-config tasks that install the harness files (the roster
    provisioner's replacement carries the tag too, and writes none)."""
    p = play()
    return [t for t in p.get("pre_tasks", []) + p["tasks"] if "agent-config" in (t.get("tags") or [])
            and "roster provisioner" not in t.get("name", "")]


def env():
    e = jinja2.Environment(undefined=jinja2.StrictUndefined)
    e.filters["bool"] = lambda v: v if isinstance(v, bool) else str(v).lower() in ("true", "yes", "1")
    e.filters["quote"] = lambda v: shlex.quote(str(v))
    return e


def value(e, template, ctx):
    """Render like Ansible, which templates a loop item's values too."""
    for _ in range(3):
        if not isinstance(template, str) or "{{" not in template:
            return template
        template = e.from_string(template).render(**ctx)
    return template


def truth(e, expr, ctx):
    if expr is None:
        return True
    exprs = expr if isinstance(expr, list) else [expr]
    return all(e.compile_expression(str(x))(**ctx) for x in exprs)


def apply(tree):
    """Apply the agent-config tasks to tree ({dest: source path}) in place."""
    e = env()
    base = {"workstation_dir": str(WORKSTATION)}
    for task in agent_tasks():
        module = next(m for m in MODULES if m in task)
        args = task[module]
        items = task.get("loop", [None])
        for item in items:
            ctx = dict(base, item=item)
            if not truth(e, task.get("when"), ctx):
                continue
            if module == "ansible.builtin.copy":
                tree[value(e, args["dest"], ctx)] = value(e, args["src"], ctx)
            elif value(e, args.get("state"), ctx) == "absent":
                tree.pop(value(e, args["path"], ctx), None)
    return tree


def old_box(tmp_path):
    """The box as the provisioner left it before 2026-12-19: the policy as
    claudeMd and the hooks inside managed-settings.json, and [[hooks.*]]
    tables in requirements.toml."""
    settings = json.loads((WORKSTATION / "managed-settings.json").read_text(encoding="utf-8"))
    old_settings = tmp_path / "old-managed-settings.json"
    old_settings.write_text(json.dumps({"claudeMd": POLICY, **settings,
                                        "hooks": render.claude_hooks(MANIFEST)}))
    old_req = tmp_path / "old-requirements.toml"
    old_req.write_text(render.policy_toml(POLICY) + '\n[features]\nhooks = true\n\n'
                       '[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ntype = "command"\n'
                       'command = "homelab codex budget turn-end"\ntimeout = 10\n')
    return {
        f"{CLAUDE_DIR}/managed-settings.json": str(old_settings),
        "/etc/codex/requirements.toml": str(old_req),
        "/etc/pi/org-policy.md": str(WORKSTATION / "org-policy.md"),
    }


def read(tree, dest):
    return pathlib.Path(tree[dest]).read_text(encoding="utf-8") if dest in tree else None


def claude_view(tree):
    """(hooks, policies) as Claude Code reads them: lists combine across files."""
    docs = [json.loads(read(tree, f"{CLAUDE_DIR}/managed-settings.json"))]
    docs += [json.loads(read(tree, d)) for d in sorted(tree)
             if d.startswith(f"{CLAUDE_DIR}/managed-settings.d/") and d.endswith(".json")]
    hooks = {}
    for doc in docs:
        for event, groups in (doc.get("hooks") or {}).items():
            hooks.setdefault(event, []).extend(groups)
    policies = [d["claudeMd"] for d in docs if "claudeMd" in d]
    if read(tree, f"{CLAUDE_DIR}/CLAUDE.md") is not None:
        policies.append(read(tree, f"{CLAUDE_DIR}/CLAUDE.md"))
    return hooks, policies


def codex_view(tree):
    req = tomllib.loads(read(tree, "/etc/codex/requirements.toml"))
    hooks = {}
    sources = [req.get("hooks") or {}]
    if read(tree, "/etc/codex/hooks.json") is not None:
        sources.append(json.loads(read(tree, "/etc/codex/hooks.json"))["hooks"])
    for source in sources:
        for event, groups in source.items():
            hooks.setdefault(event, []).extend(groups)
    return hooks, req, [req["additional_developer_instructions"]]


def flat(hooks):
    return sorted((e, g.get("matcher") or "", h["command"]) for e, gs in hooks.items() for g in gs
                  for h in g["hooks"])


@pytest.mark.parametrize("start", ["empty", "old"])
def test_each_harness_gets_every_hook_and_the_policy_once(start, tmp_path):
    tree = apply({} if start == "empty" else old_box(tmp_path))
    hooks, policies = claude_view(tree)
    assert flat(hooks) == flat(render.claude_hooks(MANIFEST))
    assert policies == [POLICY]
    hooks, req, policies = codex_view(tree)
    assert flat(hooks) == flat(render.codex_hooks(MANIFEST))
    assert req["features"] == {"hooks": True}
    assert policies == [POLICY]
    assert read(tree, "/etc/pi/org-policy.md") == POLICY


def test_policy_and_hooks_stay_out_of_the_main_files(tmp_path):
    tree = apply(old_box(tmp_path))
    assert "claudeMd" not in json.loads(read(tree, f"{CLAUDE_DIR}/managed-settings.json"))
    assert "hooks" not in json.loads(read(tree, f"{CLAUDE_DIR}/managed-settings.json"))
    assert "hooks" not in tomllib.loads(read(tree, "/etc/codex/requirements.toml"))


def test_there_is_one_mode():
    """The drop-ins load in Claude 2.1.353 and Codex 0.179.0 marks
    /etc/codex/hooks.json managed (review of 2026-12-19); a rollback is a
    revert, not a variable."""
    assert "devvm_managed_dropins" not in PLAYBOOK.read_text(encoding="utf-8")
    assert all(not t.get("when") for t in agent_tasks())


def test_codex_hooks_land_before_requirements_lose_theirs():
    """Between the two tasks Codex would run with no managed hooks."""
    names = [t["name"] for t in agent_tasks()]
    assert names.index("Deploy the Codex hooks") < names.index("Deploy the Codex requirements")


def test_structured_files_are_validated_before_install():
    """A file Claude or Codex cannot parse stops it for every user."""
    for task in agent_tasks():
        if "ansible.builtin.copy" in task:
            args = task["ansible.builtin.copy"]
            if any(s in str(args["dest"]) + str(task.get("loop", "")) for s in (".json", ".toml")):
                assert "validate" in args, task["name"]


def test_agent_shell_is_tried_before_install():
    install = next(t for t in play()["tasks"] if t.get("name") == "Install the agent hooks")
    validate = install["ansible.builtin.copy"]["validate"]
    assert "agent-shell" in validate and "-c true" in validate


def git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True,
                          text=True).stdout.strip()


@pytest.fixture()
def checkout(tmp_path):
    """A checkout of a bare origin whose master has one commit, with the
    playbook at playbooks/ as the play sees it."""
    origin = tmp_path / "origin.git"
    git(tmp_path, "init", "-q", "--bare", "-b", "master", str(origin))
    work = tmp_path / "work"
    git(tmp_path, "clone", "-q", str(origin), str(work))
    git(work, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one")
    git(work, "push", "-q", "origin", "master")
    (work / "playbooks").mkdir()
    return work


def pre_task_rc(work):
    """Run the play's checkout pre-task as Ansible would, in work."""
    [task] = [t for t in play()["pre_tasks"] if "ansible.builtin.shell" in t]
    cmd = value(env(), task["ansible.builtin.shell"], {"playbook_dir": str(work / "playbooks")})
    return subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=120)


def test_the_checkout_check_passes_on_origin_master(checkout):
    r = pre_task_rc(checkout)
    assert r.returncode == 0, r.stderr


def test_a_checkout_behind_origin_master_stops_the_play(checkout, tmp_path):
    other = tmp_path / "other"
    git(tmp_path, "clone", "-q", str(tmp_path / "origin.git"), str(other))
    git(other, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "two")
    git(other, "push", "-q", "origin", "master")
    assert pre_task_rc(checkout).returncode != 0


def test_a_checkout_ahead_of_origin_master_stops_the_play(checkout):
    """An unlanded branch would install files no one else can see, and the
    next apply from master would take them away again (review 1, rollout M1)."""
    git(checkout, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty",
        "-m", "local")
    assert pre_task_rc(checkout).returncode != 0


def test_an_unreachable_origin_stops_the_play(checkout, tmp_path):
    git(checkout, "remote", "set-url", "origin", str(tmp_path / "gone.git"))
    assert pre_task_rc(checkout).returncode != 0


def test_the_checkout_check_is_bounded_and_can_be_skipped():
    """git fetch hung past 100 s in the main checkout (review 1, harness N1);
    a fresh clone (devvm-bootstrap) or a Forgejo outage needs the skip."""
    pre = play()["pre_tasks"]
    [shell] = [t for t in pre if "ansible.builtin.shell" in t]
    assert "timeout 60 " in shell["ansible.builtin.shell"]
    assert "fetch" not in shell["ansible.builtin.shell"]
    [fail] = [t for t in pre if "ansible.builtin.fail" in t]
    assert "devvm_allow_stale_checkout=true" in fail["ansible.builtin.fail"]["msg"]
    for t in pre:
        assert "always" in (t.get("tags") or [])
        assert "devvm_allow_stale_checkout" in str(t.get("when"))


def test_a_provisioner_that_writes_machine_files_is_replaced_first():
    """The provisioner wrote the managed agent files until 2026-12-19. An old
    copy left on the box (the seed task never overwrites) whose own fetch fails
    would put its staged copies back over the play's (review 1, rollout M1)."""
    tasks = play()["tasks"]
    names = [t.get("name") for t in tasks]
    check = next(t for t in tasks if "sync_managed_config" in str(t.get("ansible.builtin.command", "")))
    replace = next(t for t in tasks if t.get("ansible.builtin.copy", {}).get("dest")
                   == "/usr/local/bin/t3-provision-users" and t.get("when"))
    assert check["register"] in str(replace["when"]) and "rc == 0" in str(replace["when"])
    assert replace["ansible.builtin.copy"].get("force", True) is True
    assert check["check_mode"] is False and check["changed_when"] is False
    assert names.index(replace["name"]) < names.index("Install the agent hooks")
    repo = (WORKSTATION.parent / "t3-provision-users.sh").read_text(encoding="utf-8")
    assert "sync_managed_config" not in repo


@pytest.mark.parametrize("text,rc", [("sync_managed_config() {\n", 0), ("install_agent_keys\n", 1)])
def test_the_old_provisioner_check_tells_old_from_new(tmp_path, text, rc):
    check = next(t for t in play()["tasks"]
                 if "sync_managed_config" in str(t.get("ansible.builtin.command", "")))
    f = tmp_path / "t3-provision-users"
    f.write_text(text)
    cmd = check["ansible.builtin.command"].replace("/usr/local/bin/t3-provision-users", str(f))
    assert subprocess.run(shlex.split(cmd)).returncode == rc


def test_user_lists_come_from_the_roster():
    v = play()["vars"]
    for key in ("devvm_claude_users", "devvm_skills_users"):
        assert isinstance(v[key], str) and "roster.yaml" in v[key], key


def test_retired_hook_scripts_are_removed_from_the_box():
    """A forwarder in a home exits 0 once its target is gone."""
    task = next(t for t in play()["tasks"] if t.get("name") == "Remove retired agent hook scripts")
    assert task["ansible.builtin.file"]["state"] == "absent"
    assert set(task["loop"]) >= {f"/usr/local/libexec/agent-hooks/{n}" for n in (
        "pre-compact-backup.sh", "post-compact-recovery.sh", "unwire-user-hooks.py")}
