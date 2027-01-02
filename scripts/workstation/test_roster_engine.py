"""Unit tests for the pure roster derivation + offboarding-diff engine.

These exercise external behaviour only (parse -> validate -> derive -> diff);
no host I/O is touched. Mirrors the pure-core pytest style used elsewhere in
the monorepo. See PRD ViktorBarzin/infra#9 (modules #1 roster engine, #5
offboarding diff).
"""

import json
import textwrap

import pytest

import roster_engine as eng


def _roster(yaml_text: str) -> "eng.Roster":
    return eng.load_roster(textwrap.dedent(yaml_text))


# --------------------------------------------------------------------------
# load_roster: parsing + structural validation (module #1)
# --------------------------------------------------------------------------


def test_parses_user_fields_and_tier():
    r = _roster(
        """
        users:
          emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
        """
    )
    u = r.users["emo"]
    assert u.os_user == "emo"
    assert u.authentik_user == "emil.barzin"
    assert u.k8s_user == "emo"
    assert u.tier == "power-user"
    assert u.namespaces == ()


def test_namespace_owner_carries_namespaces():
    r = _roster(
        """
        users:
          ancamilea: {authentik_user: ancaelena98, k8s_user: anca,
                      tier: namespace-owner, namespaces: [plotting-book]}
        """
    )
    assert r.users["ancamilea"].namespaces == ("plotting-book",)


def test_admin_tier_is_accepted():
    r = _roster(
        "users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}"
    )
    assert r.users["wizard"].tier == "admin"


def test_rejects_unknown_tier():
    with pytest.raises(eng.RosterError, match="tier"):
        _roster("users: {bob: {authentik_user: b, k8s_user: b, tier: wizard-king}}")


def test_rejects_missing_required_field():
    with pytest.raises(eng.RosterError, match="authentik_user"):
        _roster("users: {bob: {k8s_user: b, tier: power-user}}")


def test_namespace_owner_requires_namespaces():
    with pytest.raises(eng.RosterError, match="namespace"):
        _roster("users: {bob: {authentik_user: b, k8s_user: b, tier: namespace-owner}}")


def test_non_namespace_owner_must_not_set_namespaces():
    with pytest.raises(eng.RosterError, match="namespace"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            "namespaces: [x]}}"
        )


def test_empty_roster_is_valid():
    assert _roster("users: {}").users == {}


def test_missing_users_key_is_valid_empty():
    assert _roster("{}").users == {}


# --------------------------------------------------------------------------
# code_layout + repos: per-user workspace layout (~/code/<repo> clones)
# --------------------------------------------------------------------------


def test_code_layout_defaults_to_single_with_no_repos():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].code_layout == "single"
    assert r.users["emo"].repos == ()


def test_workspace_layout_carries_repos():
    r = _roster(
        """
        users:
          ancamilea: {authentik_user: ancaelena98, k8s_user: anca,
                      tier: namespace-owner, namespaces: [plotting-book],
                      code_layout: workspace, repos: [tripit]}
        """
    )
    u = r.users["ancamilea"]
    assert u.code_layout == "workspace"
    assert u.repos == ("tripit",)


def test_rejects_unknown_code_layout():
    with pytest.raises(eng.RosterError, match="code_layout"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            "code_layout: flat}}"
        )


def test_repos_require_workspace_layout():
    # repos clone to ~/code/<name>, which only exists under the workspace layout.
    with pytest.raises(eng.RosterError, match="workspace"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            "repos: [tripit]}}"
        )


@pytest.mark.parametrize(
    "bad", ["../evil", "a/b/c", "a/", "/b", "a/../b", "", ".hidden", "-flag", "o/-flag"]
)
def test_rejects_path_unsafe_repo_name(bad):
    # Repo names become root-executed clone/mv paths — reject anything that
    # isn't a plain leading-alphanumeric name.
    with pytest.raises(eng.RosterError, match="repo"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            f"code_layout: workspace, repos: ['{bad}']" "}}"
        )


def test_rejects_infra_in_repos():
    # The infra clone is implicit at ~/code/infra for workspace users.
    with pytest.raises(eng.RosterError, match="implicit"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            "code_layout: workspace, repos: [infra]}}"
        )


def test_repos_accept_owner_slash_name():
    # A repo outside viktor/ (a user's own, like ebarzin/agents) is named
    # owner/name and clones to ~/code/<name>.
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, "
        "code_layout: workspace, repos: [tv, ebarzin/agents]}}"
    )
    assert r.users["emo"].repos == ("tv", "ebarzin/agents")
    assert eng.repo_dir("ebarzin/agents") == "agents"
    assert eng.repo_dir("tv") == "tv"


def test_rejects_two_repos_with_the_same_clone_dir():
    # Both would clone to ~/code/tv; the second would silently never arrive.
    with pytest.raises(eng.RosterError, match="same directory"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            "code_layout: workspace, repos: [tv, someone/tv]}}"
        )


def test_rejects_owned_infra_in_repos():
    with pytest.raises(eng.RosterError, match="implicit"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            "code_layout: workspace, repos: [someone/infra]}}"
        )


# --------------------------------------------------------------------------
# agents_repo: the Forgejo repo whose master holds the user's AGENTS.md
# --------------------------------------------------------------------------


def test_agents_repo_defaults_to_none():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].agents_repo is None


def test_agents_repo_is_carried_into_the_desired_state_json():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, "
        "agents_repo: ebarzin/agents}, "
        "wizard: {authentik_user: v, k8s_user: wizard, tier: admin}}"
    )
    assert r.users["emo"].agents_repo == "ebarzin/agents"
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["agents_repo"] == "ebarzin/agents"
    assert d["accounts"]["wizard"]["agents_repo"] is None


# --------------------------------------------------------------------------
# dotfiles: the Forgejo repo chezmoi applies on a new box
# --------------------------------------------------------------------------


def test_dotfiles_defaults_to_none():
    r = _roster("users: {wizard: {authentik_user: v, k8s_user: wizard, tier: admin}}")
    assert r.users["wizard"].dotfiles is None
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["wizard"]["dotfiles"] is None


def test_dotfiles_is_carried_into_the_desired_state_json():
    r = _roster(
        "users: {wizard: {authentik_user: v, k8s_user: wizard, tier: admin, "
        "dotfiles: viktor/dot_files}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["wizard"]["dotfiles"] == "viktor/dot_files"


@pytest.mark.parametrize("bad", ["dot_files", "../x/d", "a/b/c", "-o/a", 7])
def test_rejects_unsafe_dotfiles(bad):
    # It becomes a clone URL that runs as the user, so owner/name only.
    with pytest.raises(eng.RosterError, match="dotfiles"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            f"dotfiles: {json.dumps(bad)}" "}}"
        )


# --------------------------------------------------------------------------
# extra_groups: a group granted to one person beyond their tier's
# --------------------------------------------------------------------------


def test_extra_groups_default_to_the_tier_groups_alone():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].extra_groups == ()
    assert eng.derive_desired_state(r, {}).accounts["emo"].groups == ("codex-shared",)


def test_docker_is_no_longer_an_extra_group():
    # docker is root on the box. emo had it for LibreOffice and his Postgres
    # tests until 2026-11-15; he now gets rootless Docker instead (Viktor).
    with pytest.raises(eng.RosterError, match="extra_groups"):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, "
            "extra_groups: [docker]}}"
        )


def test_revoked_groups_are_the_privileged_groups_outside_the_tier():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}, "
        "ns: {authentik_user: n, k8s_user: ns, tier: namespace-owner, namespaces: [ns]}, "
        "wizard: {authentik_user: v, k8s_user: wizard, tier: admin}}"
    )
    ds = eng.derive_desired_state(r, {})
    assert ds.accounts["emo"].revoked_groups == ("code-shared", "docker", "sudo")
    assert ds.accounts["ns"].revoked_groups == ("code-shared", "codex-shared", "docker", "sudo")
    assert ds.accounts["wizard"].revoked_groups == ()
    d = eng._desired_state_to_dict(ds)
    assert d["accounts"]["emo"]["revoked_groups"] == ["code-shared", "docker", "sudo"]


def test_rootless_docker_goes_to_every_account_without_the_docker_group():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}, "
        "wizard: {authentik_user: v, k8s_user: wizard, tier: admin}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["rootless_docker"] is True
    assert d["accounts"]["wizard"]["rootless_docker"] is False


@pytest.mark.parametrize("bad", [["sudo"], ["code-shared"], ["root"], ["docker"], "docker", [7], ["docker", "wheel"]])
def test_rejects_extra_groups_outside_the_allowlist(bad):
    # sudo and the admin tree come only with tier: admin, which validate
    # checks against the cluster; a roster row cannot hand them out alone.
    with pytest.raises(eng.RosterError, match="extra_groups"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            f"extra_groups: {json.dumps(bad)}" "}}"
        )


@pytest.mark.parametrize("bad", ["agents", "../x/agents", "a/b/c", "o/.git", "-o/a", 7])
def test_rejects_unsafe_agents_repo(bad):
    # The value becomes a fetch URL and a file under root's state directory,
    # so it has to be exactly owner/name with plain names on both sides.
    with pytest.raises(eng.RosterError, match="agents_repo"):
        _roster(
            "users: {bob: {authentik_user: b, k8s_user: b, tier: power-user, "
            f"agents_repo: {json.dumps(bad)}" "}}"
        )


def test_derive_accounts_carry_code_layout_and_repos():
    r = _roster(
        """
        users:
          emo:       {authentik_user: e, k8s_user: emo, tier: power-user}
          ancamilea: {authentik_user: a, k8s_user: anca, tier: namespace-owner,
                      namespaces: [plotting-book], code_layout: workspace,
                      repos: [tripit]}
        """
    )
    ds = eng.derive_desired_state(r, {})
    assert ds.accounts["emo"].code_layout == "single"
    assert ds.accounts["emo"].repos == ()
    assert ds.accounts["ancamilea"].code_layout == "workspace"
    assert ds.accounts["ancamilea"].repos == ("tripit",)


def test_desired_state_dict_includes_code_layout_and_repos():
    # The JSON adapter is the contract the bash provisioner consumes via jq.
    r = _roster(
        "users: {ancamilea: {authentik_user: a, k8s_user: anca, "
        "tier: namespace-owner, namespaces: [plotting-book], "
        "code_layout: workspace, repos: [tripit]}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["ancamilea"]["code_layout"] == "workspace"
    assert d["accounts"]["ancamilea"]["repos"] == ["tripit"]


# --------------------------------------------------------------------------
# validate_tiers: roster tier vs live k8s_users (fail-loud, module #1)
# --------------------------------------------------------------------------


def test_validate_ok_when_tiers_match():
    r = _roster(
        "users: {ancamilea: {authentik_user: a, k8s_user: anca, "
        "tier: namespace-owner, namespaces: [plotting-book]}}"
    )
    assert eng.validate_tiers(r, {"anca": "namespace-owner"}) == []


def test_validate_flags_tier_mismatch_as_error():
    # roster says power-user, cluster says namespace-owner -> a real conflict -> ERROR (abort).
    r = _roster(
        "users: {ancamilea: {authentik_user: a, k8s_user: anca, tier: power-user}}"
    )
    issues = eng.validate_tiers(r, {"anca": "namespace-owner"})
    assert len(issues) == 1
    assert issues[0].severity == "error"
    assert issues[0].os_user == "ancamilea"
    assert "power-user" in issues[0].message and "namespace-owner" in issues[0].message


def test_validate_flags_netnew_absent_as_warn():
    # emo is power-user in the roster but has no k8s_users entry yet. Onboarding the
    # workstation should still proceed; the kubectl grant is pending -> WARN, not error.
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    issues = eng.validate_tiers(r, {})
    assert len(issues) == 1
    assert issues[0].severity == "warn"
    assert "emo" in issues[0].message and "k8s_users" in issues[0].message


def test_validate_skips_admin_tier():
    # wizard (admin) is cluster-admin via a separate mechanism, not k8s_users.
    r = _roster(
        "users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}"
    )
    assert eng.validate_tiers(r, {}) == []


def test_has_blocking_errors_distinguishes_mismatch_from_absent():
    mismatch = _roster(
        "users: {ancamilea: {authentik_user: a, k8s_user: anca, tier: power-user}}"
    )
    absent = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}"
    )
    assert (
        eng.has_blocking_errors(
            eng.validate_tiers(mismatch, {"anca": "namespace-owner"})
        )
        is True
    )
    assert eng.has_blocking_errors(eng.validate_tiers(absent, {})) is False


# --------------------------------------------------------------------------
# derive_desired_state: accounts, sticky ports, ttyd map, dispatch (module #1)
# --------------------------------------------------------------------------

THREE = """
    users:
      wizard:    {authentik_user: vbarzin,     k8s_user: wizard, tier: admin}
      emo:       {authentik_user: emil.barzin, k8s_user: emo,    tier: power-user}
      ancamilea: {authentik_user: ancaelena98, k8s_user: anca,   tier: namespace-owner, namespaces: [plotting-book]}
"""

LIVE_PORTS = {"wizard": 3773, "emo": 3774, "ancamilea": 3775}


def test_derive_preserves_existing_sticky_ports():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    assert ds.ports == {"wizard": 3773, "emo": 3774, "ancamilea": 3775}


def test_derive_allocates_next_free_port_for_new_user():
    ds = eng.derive_desired_state(_roster(THREE), {"wizard": 3773})
    # emo + ancamilea are new -> next free from 3773 skipping the used 3773
    assert ds.ports["wizard"] == 3773
    assert sorted([ds.ports["emo"], ds.ports["ancamilea"]]) == [3774, 3775]


def test_derive_dispatch_keyed_by_authentik_user():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    assert ds.dispatch == {
        "vbarzin": {"os_user": "wizard", "port": 3773},
        "emil.barzin": {"os_user": "emo", "port": 3774},
        "ancaelena98": {"os_user": "ancamilea", "port": 3775},
    }


def test_derive_ttyd_map_has_one_mapping_per_user():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    body = [
        line
        for line in ds.ttyd_user_map.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    assert set(body) == {"vbarzin=wizard", "emil.barzin=emo", "ancaelena98=ancamilea"}


def _admins_body(ds):
    return [
        line
        for line in ds.ttyd_admins.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]


def test_derive_ttyd_admins_lists_only_the_admin_tier():
    # terminal-lobby's act-as switch reads this file to decide who may act as
    # another user. It cannot use Authentik group membership: every devvm user
    # is in "Home Server Admins" (that is how they reach the lobby host at
    # all), so the roster tier is the only thing that distinguishes them.
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    assert _admins_body(ds) == ["wizard"]


def test_derive_ttyd_admins_is_empty_when_nobody_is_an_admin():
    # Fails closed by construction: no admin tier, no admins, and the act-as
    # feature is simply unavailable rather than open.
    roster = _roster(
        """
        users:
          emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
        """
    )
    ds = eng.derive_desired_state(roster, {"emo": 3774})
    assert _admins_body(ds) == []


def test_derive_ttyd_admins_lists_every_admin():
    roster = _roster(
        """
        users:
          wizard: {authentik_user: vbarzin,     k8s_user: wizard, tier: admin}
          emo:    {authentik_user: emil.barzin, k8s_user: emo,    tier: admin}
        """
    )
    ds = eng.derive_desired_state(roster, {"wizard": 3773, "emo": 3774})
    assert sorted(_admins_body(ds)) == ["emo", "wizard"]


def test_derive_ttyd_admins_carries_a_do_not_edit_header():
    # Same provenance note as the user map: this file is regenerated hourly,
    # so a hand edit would be silently reverted.
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    assert ds.ttyd_admins.startswith("#")
    assert "roster.yaml" in ds.ttyd_admins


def test_derive_accounts_assign_tier_groups_and_shell():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    assert ds.accounts["wizard"].groups == ("code-shared", "codex-shared", "docker", "sudo")
    # The shared ChatGPT login (/opt/codex-shared) goes to admins and power
    # users, as on the box today; a namespace-owner does not get it.
    assert ds.accounts["emo"].groups == ("codex-shared",)
    assert ds.accounts["ancamilea"].groups == ()
    assert ds.accounts["emo"].shell == "/bin/zsh"


def test_derive_is_deterministic():
    r = _roster(THREE)
    assert eng.derive_desired_state(r, LIVE_PORTS) == eng.derive_desired_state(
        r, LIVE_PORTS
    )


# --------------------------------------------------------------------------
# derive_desired_state: per-user playwright-mcp ports (reproducible browser MCP)
# --------------------------------------------------------------------------

# wizard (admin) IS a roster user, so playwright ports are allocated for every
# user incl. the admin, from PLAYWRIGHT_BASE_PORT=8931. The live in-session
# assignment is wizard 8931, emo 8932, ancamilea 8933.
LIVE_PLAYWRIGHT_PORTS = {"wizard": 8931, "emo": 8932, "ancamilea": 8933}


def test_derive_allocates_playwright_ports_for_all_users_incl_admin():
    ds = eng.derive_desired_state(_roster(THREE), {})
    # fresh box: sorted os_user order (ancamilea, emo, wizard) from 8931
    assert ds.playwright_ports == {"ancamilea": 8931, "emo": 8932, "wizard": 8933}


def test_derive_preserves_existing_sticky_playwright_ports():
    # Seeded with the live assignment -> preserved exactly (nobody's port moves).
    ds = eng.derive_desired_state(
        _roster(THREE), {}, existing_playwright_ports=LIVE_PLAYWRIGHT_PORTS
    )
    assert ds.playwright_ports == LIVE_PLAYWRIGHT_PORTS


def test_derive_allocates_next_free_playwright_port_for_new_user():
    # Existing users sticky; a brand-new user gets the next free port from 8931.
    ds = eng.derive_desired_state(
        _roster(THREE), {}, existing_playwright_ports={"wizard": 8931, "emo": 8932}
    )
    assert ds.playwright_ports["wizard"] == 8931
    assert ds.playwright_ports["emo"] == 8932
    assert ds.playwright_ports["ancamilea"] == 8933  # next free, skipping 8931/8932


def test_playwright_ports_are_disjoint_from_t3_ports():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS, LIVE_PLAYWRIGHT_PORTS)
    assert set(ds.ports.values()).isdisjoint(ds.playwright_ports.values())


def test_desired_state_dict_includes_playwright_ports():
    # The JSON adapter is the contract the bash provisioner consumes via jq.
    d = eng._desired_state_to_dict(
        eng.derive_desired_state(_roster(THREE), {}, LIVE_PLAYWRIGHT_PORTS)
    )
    assert d["playwright_ports"] == LIVE_PLAYWRIGHT_PORTS


# --------------------------------------------------------------------------
# groups_to_add: the additive-only invariant (module #1)
# --------------------------------------------------------------------------


def test_groups_to_add_returns_only_missing():
    assert eng.groups_to_add(("sudo", "docker", "code-shared"), ("docker",)) == [
        "code-shared",
        "sudo",
    ]


def test_groups_to_add_never_proposes_removal_of_extra_groups():
    # emo currently has code-shared+docker (legacy). A power-user reconcile wants
    # no groups -> must NOT strip anything (additive-only invariant).
    assert eng.groups_to_add((), ("code-shared", "docker")) == []


def test_groups_to_add_idempotent_when_all_present():
    assert eng.groups_to_add(("sudo",), ("sudo", "docker")) == []


# --------------------------------------------------------------------------
# offboarding diff: staged plan, destructive never auto (module #5)
# --------------------------------------------------------------------------


def test_to_deprovision_is_old_minus_new():
    old = _roster(THREE)
    new = _roster(
        """
        users:
          wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}
          emo:    {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
        """
    )
    assert eng.to_deprovision(old, new) == ["ancamilea"]


def test_to_deprovision_empty_when_nothing_removed():
    r = _roster(THREE)
    assert eng.to_deprovision(r, r) == []


def test_offboard_plan_reversible_cut_targets_exactly_the_removed_user():
    old = _roster(THREE)
    new = _roster(
        "users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}"
    )
    plan = eng.offboard_plan(old, new, include_destructive=False)
    cut_users = {a.os_user for a in plan}
    assert cut_users == {"emo", "ancamilea"}
    assert all(a.reversible for a in plan)


def test_offboard_plan_excludes_destructive_by_default():
    old = _roster(THREE)
    new = _roster(
        "users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}"
    )
    auto = eng.offboard_plan(old, new, include_destructive=False)
    assert all(a.kind != "userdel_archive" for a in auto)


def test_offboard_plan_includes_destructive_only_when_explicitly_requested():
    old = _roster(THREE)
    new = _roster(
        "users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}"
    )
    full = eng.offboard_plan(old, new, include_destructive=True)
    destructive = [a for a in full if a.kind == "userdel_archive"]
    assert {a.os_user for a in destructive} == {"emo", "ancamilea"}
    assert all(not a.reversible for a in destructive)


def test_claude_auth_defaults_to_enabled():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].claude_auth is True


def test_claude_auth_can_be_disabled_per_user():
    # For a roster member who has an account but does not use Claude here.
    # The per-user timer would otherwise fail every ~6h forever and alert,
    # because there is no credential to validate or restore.
    r = _roster(
        """
        users:
          ancamilea: {authentik_user: ancaelena98, k8s_user: anca,
                      tier: namespace-owner, namespaces: [plotting-book],
                      claude_auth: false}
        """
    )
    assert r.users["ancamilea"].claude_auth is False


def test_claude_auth_must_be_a_bool():
    with pytest.raises(eng.RosterError):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, "
            "tier: power-user, claude_auth: nope}}"
        )


def test_claude_auth_flows_through_to_the_account():
    # The provisioner reads the ACCOUNT, not the roster user, so the flag is
    # only load-bearing if it survives derive_desired_state.
    r = _roster(
        """
        users:
          ancamilea: {authentik_user: ancaelena98, k8s_user: anca,
                      tier: namespace-owner, namespaces: [plotting-book],
                      claude_auth: false}
          emo: {authentik_user: e, k8s_user: emo, tier: power-user}
        """
    )
    ds = eng.derive_desired_state(r, {})
    assert ds.accounts["ancamilea"].claude_auth is False
    assert ds.accounts["emo"].claude_auth is True


def test_parked_defaults_to_false():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].parked is False


def test_parked_must_be_a_bool():
    with pytest.raises(eng.RosterError):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, "
            "tier: power-user, parked: yes-please}}"
        )


def test_parked_implies_claude_auth_off_in_the_derived_account():
    # The provisioner acts on the ACCOUNT. A parked account must not report
    # claude_auth: true, or the desired state would claim a daemon should run
    # that we have just decided to stop.
    r = _roster(
        """
        users:
          ancamilea: {authentik_user: ancaelena98, k8s_user: anca,
                      tier: namespace-owner, namespaces: [plotting-book],
                      parked: true}
        """
    )
    ds = eng.derive_desired_state(r, {})
    assert ds.accounts["ancamilea"].parked is True
    assert ds.accounts["ancamilea"].claude_auth is False


def test_parking_does_not_touch_the_rest_of_the_account():
    # Parking is reversible: the account, layout and repos must survive so
    # flipping the flag back restores the user exactly.
    r = _roster(
        """
        users:
          ancamilea: {authentik_user: ancaelena98, k8s_user: anca,
                      tier: namespace-owner, namespaces: [plotting-book],
                      code_layout: workspace, repos: [tripit], parked: true}
        """
    )
    a = eng.derive_desired_state(r, {}).accounts["ancamilea"]
    assert a.tier == "namespace-owner"
    assert a.code_layout == "workspace"
    assert a.repos == ("tripit",)


def test_t3_serve_defaults_to_true():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["t3_serve"] is True


def test_t3_serve_must_be_a_bool():
    with pytest.raises(eng.RosterError):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, "
            "tier: power-user, t3_serve: sometimes}}"
        )


def test_t3_serve_false_stops_only_t3():
    # emo works in terminal sessions and does not use T3 (Viktor, 2026-12-16).
    # His T3 server stops; his other daemons keep running, unlike parked.
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, "
        "tier: power-user, t3_serve: false}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["t3_serve"] is False
    assert d["accounts"]["emo"]["parked"] is False
    assert d["accounts"]["emo"]["claude_auth"] is True


def test_t3_serve_false_leaves_the_user_out_of_dispatch():
    # tmux-api polls every dispatch.json user's T3; a stopped server listed
    # there fired T3LobbyCallsFailing for emo (2026-12-16).
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, "
        "t3_serve: false, t3_port: 3774, t3_host: t3-emo}, "
        "wizard: {authentik_user: v, k8s_user: wizard, tier: admin, t3_port: 3773}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert "e" not in d["dispatch"]
    assert d["dispatch"]["v"]["port"] == 3773
    assert d["ports"]["emo"] == 3774
    assert "e=emo" in d["ttyd_user_map"]


def test_parked_user_is_left_out_of_dispatch():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, "
        "tier: power-user, parked: true}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["dispatch"] == {}


def test_parked_implies_t3_serve_off():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, "
        "tier: power-user, parked: true}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["t3_serve"] is False


def test_full_name_reaches_the_desired_account():
    # contacts.every-member: agent-api shows the first word of the account's
    # full name (GECOS), so "ask Viktor" maps to wizard (spec 001-agent-inbox).
    r = _roster(
        'users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, '
        'full_name: "Emil Barzin"}}'
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["full_name"] == "Emil Barzin"


def test_full_name_is_optional():
    # contacts.every-member: no full name, and agent-api shows the account name.
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["full_name"] is None


@pytest.mark.parametrize(
    "bad",
    ['""', '"  "', '"Emil:Barzin"', '"Emil, Room 1"', '"Emil\\nBarzin"', "42"],
)
def test_full_name_rejects_what_breaks_the_gecos_field(bad):
    # contacts.every-member: a colon or newline corrupts /etc/passwd and a
    # comma starts the next GECOS subfield, which agent-api cuts off.
    with pytest.raises(eng.RosterError, match="full_name"):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, "
            f"tier: power-user, full_name: {bad}}}}}"
        )


def test_forgejo_user_reaches_the_desired_account():
    # ensure_forgejo_pat in t3-provision-users.sh reads it from the desired
    # state to keep that login's PAT scoped; dropped here, no PAT is checked.
    r = _roster(
        "users: {anca: {authentik_user: a, k8s_user: anca, tier: namespace-owner, "
        "namespaces: [book], forgejo_user: anca}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["anca"]["forgejo_user"] == "anca"


@pytest.mark.parametrize("bad", ['""', '"an ca"', '"-anca"', '"anca/x"', "42"])
def test_forgejo_user_rejects_what_is_not_a_login(bad):
    # It goes into a Forgejo API path and a ~/.git-credentials line.
    with pytest.raises(eng.RosterError, match="forgejo_user"):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, "
            f"tier: power-user, forgejo_user: {bad}}}}}"
        )


def test_infra_push_defaults_to_false_so_infra_changes_go_through_a_fork():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["infra_push"] is False


def test_infra_push_must_be_a_bool():
    with pytest.raises(eng.RosterError):
        _roster(
            "users: {emo: {authentik_user: e, k8s_user: emo, "
            "tier: power-user, infra_push: always}}"
        )


def test_infra_push_reaches_the_provisioner():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, "
        "tier: power-user, infra_push: true}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["infra_push"] is True


def test_an_unparked_user_keeps_its_declared_claude_auth():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, "
        "tier: power-user, claude_auth: false}}"
    )
    ds = eng.derive_desired_state(r, {})
    assert ds.accounts["emo"].parked is False
    assert ds.accounts["emo"].claude_auth is False


# --------------------------------------------------------------------------
# Membership sync — Authentik's T3 Users group is the one user list
# --------------------------------------------------------------------------
#
# The group carries one bit (member or not); the roster carries policy. So the
# diff has exactly three outcomes per person, and the two that act are keyed on
# `authentik_user`, never on the OS name — the two differ for real users
# (emil.barzin -> emo).


def test_a_member_with_a_row_is_left_alone():
    r = _roster("users: {emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}}")
    plan = eng.membership_plan({"emil.barzin"}, r)
    assert plan.provision == []
    assert plan.deprovision == []
    assert plan.conflicts == []


def test_a_member_with_no_row_is_provisioned_at_the_floor_tier():
    plan = eng.membership_plan({"newperson"}, _roster("users: {}"))
    assert plan.deprovision == []
    (u,) = plan.provision
    assert u.authentik_user == "newperson"
    assert u.os_user == "newperson"
    assert u.k8s_user == "newperson"
    # The floor is the least-privileged tier that still makes the box useful,
    # and matches what provision-user.yml already writes into k8s_users.
    assert u.tier == "namespace-owner"
    assert u.namespaces == ("newperson",)
    assert u.code_layout == "workspace"
    assert u.repos == ()


def test_a_row_whose_user_left_the_group_is_deprovisioned():
    r = _roster(
        "users: {emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user},"
        " wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}"
    )
    plan = eng.membership_plan({"vbarzin"}, r)
    assert plan.provision == []
    assert plan.deprovision == ["emo"]


def test_an_email_shaped_group_member_matches_on_its_local_part():
    r = _roster("users: {emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}}")
    # Authentik usernames in this instance ARE emails; the roster stores the
    # local part, and /etc/ttyd-user-map keys on it too.
    assert eng.membership_plan({"emil.barzin@gmail.com"}, r).deprovision == []


def test_an_os_name_is_sanitised_for_unix_but_the_identity_is_kept_verbatim():
    (u,) = eng.membership_plan({"Anca.Elena98"}, _roster("users: {}")).provision
    assert u.os_user == "anca_elena98"  # unix-safe
    assert u.authentik_user == "Anca.Elena98"  # the identity is not rewritten


def test_a_colliding_os_name_is_reported_rather_than_guessed():
    # a.b and a_b both sanitise to a_b; the second must not silently land on the
    # first one's account.
    r = _roster("users: {a_b: {authentik_user: a.b, k8s_user: a_b, tier: power-user}}")
    plan = eng.membership_plan({"a.b", "a_b"}, r)
    assert plan.provision == []
    assert len(plan.conflicts) == 1
    assert "a_b" in plan.conflicts[0]


def test_an_admin_is_never_deprovisioned_by_a_membership_diff():
    # A locked-out admin cannot fix the automation that locked them out, and
    # group membership is exactly what this would revoke.
    r = _roster("users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}}")
    plan = eng.membership_plan(set(), r)
    assert plan.deprovision == []
    assert plan.protected == ["wizard"]


# --------------------------------------------------------------------------
# Roster text edits — the file is heavily commented, so edits are textual
# --------------------------------------------------------------------------

_LIVE_SHAPE = """\
# a header comment that must survive
users:
  wizard:    {authentik_user: vbarzin, k8s_user: wizard, tier: admin}  # trailing note
  emo:       {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
  #  a pre-existing indented comment
# gheorghe:  {authentik_user: vabbit81, k8s_user: vabbit81, tier: namespace-owner}
"""


def test_commenting_a_user_out_removes_them_from_the_parsed_roster():
    out = eng.comment_out_user(_LIVE_SHAPE, "emo", note="left T3 Users 2026-08-17")
    assert "emo" not in eng.load_roster(out).users
    assert "wizard" in eng.load_roster(out).users


def test_commenting_a_user_out_keeps_every_other_line_byte_identical():
    out = eng.comment_out_user(_LIVE_SHAPE, "emo", note="n")
    before = [l for l in _LIVE_SHAPE.splitlines() if "emo:" not in l]
    after = [l for l in out.splitlines() if "emo:" not in l and "n" != l.strip("# ")]
    assert before == [l for l in after if l in before]
    assert "# a header comment that must survive" in out
    assert "# trailing note" in out


def test_commenting_a_user_out_records_the_note_and_the_original_line():
    out = eng.comment_out_user(_LIVE_SHAPE, "emo", note="left T3 Users 2026-08-17")
    assert "left T3 Users 2026-08-17" in out
    assert "authentik_user: emil.barzin" in out  # the row is preserved, commented


def test_commenting_out_an_absent_user_is_an_error_not_a_silent_noop():
    with pytest.raises(eng.RosterError):
        eng.comment_out_user(_LIVE_SHAPE, "nobody", note="n")


def test_a_commented_user_is_not_matched_by_the_membership_diff():
    out = eng.comment_out_user(_LIVE_SHAPE, "emo", note="n")
    plan = eng.membership_plan({"vbarzin"}, eng.load_roster(out))
    assert plan.deprovision == []


def test_appending_a_user_makes_them_parse_with_the_floor_policy():
    (u,) = eng.membership_plan({"newperson"}, _roster("users: {}")).provision
    out = eng.append_user(_LIVE_SHAPE, u, note="joined T3 Users 2026-08-17")
    parsed = eng.load_roster(out).users["newperson"]
    assert parsed.authentik_user == "newperson"
    assert parsed.tier == "namespace-owner"
    assert parsed.namespaces == ("newperson",)
    assert "joined T3 Users 2026-08-17" in out
    assert "# a header comment that must survive" in out


def test_appending_a_user_twice_is_refused():
    (u,) = eng.membership_plan({"newperson"}, _roster("users: {}")).provision
    once = eng.append_user(_LIVE_SHAPE, u, note="n")
    with pytest.raises(eng.RosterError):
        eng.append_user(once, u, note="n")


def test_a_round_trip_through_both_edits_leaves_the_roster_as_it_started():
    (u,) = eng.membership_plan({"newperson"}, _roster("users: {}")).provision
    added = eng.append_user(_LIVE_SHAPE, u, note="n")
    removed = eng.comment_out_user(added, "newperson", note="n")
    assert "newperson" not in eng.load_roster(removed).users
    assert set(eng.load_roster(removed).users) == set(eng.load_roster(_LIVE_SHAPE).users)


# --------------------------------------------------------------------------
# CLI adapter — the shell's only entrypoint into this engine
# --------------------------------------------------------------------------
#
# These exist because a first cut of the reversible-cut wiring hand-loaded this
# module with importlib and got `AttributeError: 'NoneType' object has no
# attribute '__dict__'` from @dataclass (a module executed without being
# registered in sys.modules cannot resolve its own annotations). The shell had
# `|| true` on it, so the cut computed nothing, silently. A subcommand plus a
# test is the fix for both halves.


def _write(tmp_path, name, text):
    p = tmp_path / name
    p.write_text(textwrap.dedent(text))
    return str(p)


def test_the_deprovision_subcommand_names_users_dropped_from_the_roster(tmp_path, capsys):
    old = _write(tmp_path, "old.yaml", """\
        users:
          wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}
          gone:   {authentik_user: g, k8s_user: g, tier: power-user}
        """)
    new = _write(tmp_path, "new.yaml", """\
        users:
          wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}
        """)
    rc = eng._main(["deprovision", "--old", old, "--new", new])
    assert rc == 0
    assert capsys.readouterr().out.split() == ["gone"]


def test_the_deprovision_subcommand_says_nothing_when_nobody_left(tmp_path, capsys):
    same = _write(tmp_path, "r.yaml", """\
        users:
          wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}
        """)
    assert eng._main(["deprovision", "--old", same, "--new", same]) == 0
    assert capsys.readouterr().out.strip() == ""


def test_the_membership_subcommand_reports_without_touching_the_file(tmp_path, capsys):
    roster = _write(tmp_path, "r.yaml", """\
        users:
          emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
        """)
    members = _write(tmp_path, "m.json", '["vbarzin@gmail.com"]')
    before = open(roster, encoding="utf-8").read()
    assert eng._main(["membership", "--roster", roster, "--group-members-json", members]) == 0
    assert json.loads(capsys.readouterr().out)["deprovision"] == ["emo"]
    assert open(roster, encoding="utf-8").read() == before  # report only


def test_the_membership_subcommand_rewrites_the_roster_with_apply(tmp_path, capsys):
    roster = _write(tmp_path, "r.yaml", """\
        users:
          emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
        """)
    members = _write(tmp_path, "m.json", '["newperson"]')
    rc = eng._main(["membership", "--roster", roster, "--group-members-json", members,
                    "--apply", "--note", "2026-08-17"])
    assert rc == 0
    out = json.loads(capsys.readouterr().out)
    assert out["applied"] is True
    users = eng.load_roster_file(roster).users
    assert "newperson" in users and "emo" not in users


def test_a_conflict_exits_non_zero_so_the_pipeline_surfaces_it(tmp_path, capsys):
    roster = _write(tmp_path, "r.yaml", """\
        users:
          a_b: {authentik_user: a.b, k8s_user: a_b, tier: power-user}
        """)
    members = _write(tmp_path, "m.json", '["a.b", "a_b"]')
    assert eng._main(["membership", "--roster", roster, "--group-members-json", members]) == 1


def _sudoers_body(ds):
    return [
        line
        for line in ds.ttyd_sudoers.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]


# The sudo grant was the one derived file on the box with no generator: the map,
# the admin list and dispatch.json all came from here, while /etc/sudoers.d/
# ttyd-users was hand-maintained. On 2026-08-29 a stale copy of it shipped in
# terminal-lobby's package and revoked two users' terminals on install. Deriving
# it from the same desired state gives it one writer, and offboarding already
# works because a removed roster row simply stops producing a line.
def test_derive_ttyd_sudoers_grants_every_non_service_user():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    body = _sudoers_body(ds)
    targets = [l.split("(", 1)[1].split(")", 1)[0] for l in body]
    # wizard runs the services, so it never appears as a TARGET; root does, for
    # the three wrapper scripts that need it.
    assert targets == ["ancamilea", "emo", "root"]
    assert all(l.startswith("wizard ALL=(") for l in body)


def test_derive_ttyd_sudoers_scopes_each_grant_to_named_binaries():
    # Never (ALL). The grant is the security boundary between users on this box,
    # so it names the binaries the service is allowed to run as someone else.
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    for line in _sudoers_body(ds):
        assert "NOPASSWD:" in line
        assert "ALL\n" not in line
        cmds = line.split("NOPASSWD:", 1)[1]
        assert cmds.strip() != "ALL"
        for c in cmds.split(","):
            assert c.strip().startswith("/"), f"not an absolute path: {c!r}"


def test_derive_ttyd_sudoers_keeps_the_root_grant_for_the_wrappers():
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    root = [l for l in _sudoers_body(ds) if l.startswith("wizard ALL=(root)")]
    assert len(root) == 1
    for wrapper in (
        "/usr/local/bin/tmux-restore-user",
        "/usr/local/bin/tmux-user-setfacl",
        "/usr/local/bin/tmux-persist-forget",
    ):
        assert wrapper in root[0]


def test_derive_ttyd_sudoers_drops_a_removed_user():
    # The offboarding property: a roster row that is gone produces no grant, so
    # the next reconcile revokes it. This is the behaviour a hand-maintained
    # file did not have.
    roster = _roster(
        """
        users:
          wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}
          emo:    {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}
        """
    )
    ds = eng.derive_desired_state(roster, {"wizard": 3773, "emo": 3774})
    targets = [l.split("(", 1)[1].split(")", 1)[0] for l in _sudoers_body(ds)]
    assert "ancamilea" not in targets
    assert targets == ["emo", "root"]


def test_derive_ttyd_sudoers_is_only_the_root_grant_for_a_lone_service_user():
    # A one-person box needs no cross-user grant at all — that is single-user
    # mode, which never calls sudo. The root line stays for the wrappers.
    roster = _roster(
        """
        users:
          wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}
        """
    )
    ds = eng.derive_desired_state(roster, {"wizard": 3773})
    assert _sudoers_body(ds) == [
        "wizard ALL=(root) NOPASSWD: /usr/local/bin/tmux-restore-user, "
        "/usr/local/bin/tmux-user-setfacl, /usr/local/bin/tmux-persist-forget, "
        "/usr/local/bin/t3-mint"
    ]


def test_derive_ttyd_sudoers_says_it_is_generated():
    # Same header contract as the map and the admin list: anyone opening the
    # live file learns not to edit it.
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    assert "DO NOT EDIT BY HAND" in ds.ttyd_sudoers
    assert "roster.yaml" in ds.ttyd_sudoers


def test_derive_carries_the_authentik_username_per_account():
    """The browser-bridge CLI token is minted per Authentik identity, not per
    OS account, and the provisioner reads the pairing out of the derived
    state. Before this the derived state dropped authentik_user, so the loop
    that writes ~/.config/browser-bridge/token had no name to mint against."""
    r = _roster(
        "users: {wizard: {authentik_user: vbarzin, k8s_user: wizard, tier: admin}, "
        "emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user}}"
    )
    ds = eng.derive_desired_state(r, {})
    assert ds.accounts["wizard"].authentik_user == "vbarzin"
    assert ds.accounts["emo"].authentik_user == "emil.barzin"

    d = eng._desired_state_to_dict(ds)
    assert d["accounts"]["emo"]["authentik_user"] == "emil.barzin"


# --------------------------------------------------------------------------
# Pinned T3 ports and per-user T3 hosts (2026-11-01, T3 hosts Claude)
# --------------------------------------------------------------------------
# Terraform builds each user's t3 host and points its native routes at the
# user's port, so the port has to be written in the roster rather than chosen
# on the box. t3_host is the first DNS label of the user's host.

PINNED = """
    users:
      wizard: {authentik_user: vbarzin,     k8s_user: wizard, tier: admin,      t3_port: 3773, t3_host: t3}
      emo:    {authentik_user: emil.barzin, k8s_user: emo,    tier: power-user, t3_port: 3774, t3_host: t3-emo}
      anca:   {authentik_user: ancaelena98, k8s_user: anca,   tier: namespace-owner, namespaces: [plotting-book]}
"""


def test_parses_t3_port_and_host():
    u = _roster(PINNED).users["emo"]
    assert u.t3_port == 3774
    assert u.t3_host == "t3-emo"
    assert _roster(PINNED).users["anca"].t3_port is None
    assert _roster(PINNED).users["anca"].t3_host is None


def test_pinned_port_wins_over_the_sticky_one():
    ds = eng.derive_desired_state(_roster(PINNED), {"wizard": 3776, "emo": 3774})
    assert ds.ports["wizard"] == 3773


def test_unpinned_user_skips_pinned_ports():
    ds = eng.derive_desired_state(_roster(PINNED), {})
    assert ds.ports == {"wizard": 3773, "emo": 3774, "anca": 3775}


def test_unpinned_sticky_port_that_clashes_with_a_pin_moves():
    # anca's sticky port is now emo's pin: the pin is the reviewed decision, so
    # anca is reallocated rather than the two sharing a port.
    ds = eng.derive_desired_state(_roster(PINNED), {"anca": 3774})
    assert ds.ports["emo"] == 3774
    assert ds.ports["anca"] == 3775


def test_two_rows_pinning_one_port_are_refused():
    with pytest.raises(eng.RosterError, match="t3_port"):
        _roster(
            """
            users:
              wizard: {authentik_user: vbarzin,     k8s_user: wizard, tier: admin,      t3_port: 3773}
              emo:    {authentik_user: emil.barzin, k8s_user: emo,    tier: power-user, t3_port: 3773}
            """
        )


def test_two_rows_with_one_host_are_refused():
    with pytest.raises(eng.RosterError, match="t3_host"):
        _roster(
            """
            users:
              wizard: {authentik_user: vbarzin,     k8s_user: wizard, tier: admin,      t3_port: 3773, t3_host: t3}
              emo:    {authentik_user: emil.barzin, k8s_user: emo,    tier: power-user, t3_port: 3774, t3_host: t3}
            """
        )


def test_host_without_a_pinned_port_is_refused():
    # Terraform needs the port to route the host's native requests.
    with pytest.raises(eng.RosterError, match="t3_port"):
        _roster(
            """
            users:
              emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user, t3_host: t3-emo}
            """
        )


@pytest.mark.parametrize("host", ["T3", "t3.viktorbarzin.me", "-t3", "t3-", "t3_emo", ""])
def test_host_must_be_one_dns_label(host):
    with pytest.raises(eng.RosterError, match="t3_host"):
        _roster(
            f"""
            users:
              emo: {{authentik_user: emil.barzin, k8s_user: emo, tier: power-user, t3_port: 3774, t3_host: "{host}"}}
            """
        )


@pytest.mark.parametrize("port", [3772, 3780, 8080, "3774", True])
def test_pinned_port_must_be_in_the_t3_range(port):
    # 3773-3779 is the range the devvm firewall closes to everything but
    # Traefik; 3780 is t3-dispatch itself.
    with pytest.raises(eng.RosterError, match="t3_port"):
        _roster(
            f"""
            users:
              emo: {{authentik_user: emil.barzin, k8s_user: emo, tier: power-user, t3_port: {json.dumps(port)}}}
            """
        )


def test_allocation_never_reaches_the_dispatch_port():
    users = "\n".join(
        f"      u{i}: {{authentik_user: a{i}, k8s_user: u{i}, tier: power-user}}"
        for i in range(8)
    )
    with pytest.raises(eng.RosterError, match="free T3 port"):
        eng.derive_desired_state(_roster("users:\n" + users), {})


def test_dispatch_carries_the_host_when_the_row_has_one():
    ds = eng.derive_desired_state(_roster(PINNED), {})
    assert ds.dispatch == {
        "vbarzin": {"os_user": "wizard", "port": 3773, "host": "t3"},
        "emil.barzin": {"os_user": "emo", "port": 3774, "host": "t3-emo"},
        "ancaelena98": {"os_user": "anca", "port": 3775},
    }


# t3_guests names other roster rows who may also sign in to this row's T3
# host. The dispatch keys on Authentik usernames, so the engine resolves each
# guest to theirs. A guest whose row is gone (the membership sync comments out
# a non-member) is dropped rather than failing the whole reconcile.
GUESTS = """
    users:
      wizard: {authentik_user: vbarzin,     k8s_user: wizard, tier: admin,      t3_port: 3773, t3_host: t3}
      emo:    {authentik_user: emil.barzin, k8s_user: emo,    tier: power-user, t3_port: 3774, t3_host: t3-emo, t3_guests: [wizard, gone]}
"""


def test_dispatch_lists_the_guests_of_a_host_by_authentik_user():
    ds = eng.derive_desired_state(_roster(GUESTS), {})
    assert ds.dispatch["emil.barzin"]["guests"] == ["vbarzin"]
    assert "guests" not in ds.dispatch["vbarzin"]


def test_guests_need_a_host():
    with pytest.raises(eng.RosterError, match="t3_guests"):
        _roster(
            """
            users:
              emo: {authentik_user: emil.barzin, k8s_user: emo, tier: power-user, t3_guests: [wizard]}
            """
        )


@pytest.mark.parametrize("guests", ["wizard", [1], ["Wiz ard"], ["emo"]])
def test_guests_must_be_a_list_of_other_os_users(guests):
    with pytest.raises(eng.RosterError, match="t3_guests"):
        _roster(
            f"""
            users:
              emo: {{authentik_user: emil.barzin, k8s_user: emo, tier: power-user, t3_port: 3774, t3_host: t3-emo, t3_guests: {json.dumps(guests)}}}
            """
        )


def test_ttyd_sudoers_lets_the_lobby_mint_t3_pairing_codes():
    # terminal-lobby's services run as the service user and pair a user's T3
    # through t3-mint, which validates its argument against the user map.
    ds = eng.derive_desired_state(_roster(PINNED), {})
    root = [l for l in _sudoers_body(ds) if l.startswith("wizard ALL=(root)")]
    assert "/usr/local/bin/t3-mint" in root[0]


def test_ttyd_sudoers_lets_tmux_api_reach_the_inbox_as_each_user():
    # terminal-lobby spec 001 US8 (lobby.as-the-person): the lobby bell reads
    # and answers a person's inbox through a child "tmux-api -privop
    # inbox-bridge" run as that person, because agent-api takes the sender from
    # the socket's SO_PEERCRED uid. The service user needs tmux-api in each
    # per-user grant, and never as root.
    ds = eng.derive_desired_state(_roster(THREE), LIVE_PORTS)
    body = _sudoers_body(ds)
    per_user = [l for l in body if not l.startswith("wizard ALL=(root)")]
    assert per_user
    for line in per_user:
        cmds = [c.strip() for c in line.split("NOPASSWD:", 1)[1].split(",")]
        assert "/usr/local/bin/tmux-api" in cmds
    root = [l for l in body if l.startswith("wizard ALL=(root)")]
    assert "/usr/local/bin/tmux-api" not in root[0]


def test_agent_pool_defaults_to_off():
    # spec 003 switch.per-user: users move to the Pool one at a time.
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].agent_pool is False


def test_agent_pool_reaches_the_desired_state():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, agent_pool: true}}")
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["agent_pool"] is True


def test_agent_pool_must_be_a_bool():
    with pytest.raises(eng.RosterError, match="agent_pool"):
        _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, agent_pool: yes-please}}")


def test_sources_per_user_switch_session_viewer_defaults_to_off():
    # spec 006 sources.per-user-switch: one roster entry turns a user on.
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user}}")
    assert r.users["emo"].session_viewer is False
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["session_viewer"] is False


def test_sources_per_user_switch_session_viewer_reaches_the_desired_state():
    r = _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, session_viewer: true}}")
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["session_viewer"] is True


def test_sources_per_user_switch_session_viewer_is_off_for_a_parked_user():
    r = _roster(
        "users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, "
        "session_viewer: true, parked: true}}"
    )
    d = eng._desired_state_to_dict(eng.derive_desired_state(r, {}))
    assert d["accounts"]["emo"]["session_viewer"] is False


def test_sources_per_user_switch_session_viewer_must_be_a_bool():
    with pytest.raises(eng.RosterError, match="session_viewer"):
        _roster("users: {emo: {authentik_user: e, k8s_user: emo, tier: power-user, session_viewer: yes-please}}")


def test_sources_per_user_switch_the_committed_roster_switches_on_three_users():
    # spec 006 sources.per-user-switch: wizard, emo and ivanpetrov are on.
    import pathlib

    text = (pathlib.Path(__file__).parent / "roster.yaml").read_text()
    on = sorted(u for u, spec in eng.load_roster(text).users.items() if spec.session_viewer)
    assert on == ["emo", "ivanpetrov", "wizard"]
