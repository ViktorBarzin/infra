"""Tests for apparmor-unused-userns, run against a fake /etc/apparmor.d.

    python3 -m pytest playbooks/files/k8s-node/test_apparmor_unused_userns.py

The script must list only the profiles Ubuntu ships to let one desktop
program create user namespaces, and only when that program is absent. A
profile that confines something, or whose program exists, must never be
listed: the playbook moves every listed profile out of /etc/apparmor.d.
"""

import subprocess
from pathlib import Path

SCRIPT = Path(__file__).parent / "apparmor-unused-userns"

USERNS_ONLY = """abi <abi/4.0>,
include <tunables/global>

profile {name} {attach} flags=(unconfined) {{
  userns,

  include if exists <local/{name}>
}}
"""


def write(d: Path, name: str, text: str) -> None:
    (d / name).write_text(text)


def run(tmp_path: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(SCRIPT), "--dir", str(tmp_path / "apparmor.d"), "--root", str(tmp_path / "root")],
        capture_output=True, text=True, check=False,
    )


def setup(tmp_path: Path) -> Path:
    d = tmp_path / "apparmor.d"
    d.mkdir()
    (tmp_path / "root" / "usr" / "bin").mkdir(parents=True)
    return d


def listed(tmp_path: Path) -> set[str]:
    result = run(tmp_path)
    assert result.returncode == 0, result.stderr
    return set(result.stdout.split())


def test_lists_a_userns_grant_for_a_missing_program(tmp_path: Path) -> None:
    d = setup(tmp_path)
    write(d, "chrome", USERNS_ONLY.format(name="chrome", attach="/{,opt/google/chrome/}chrome"))
    write(d, "MongoDB_Compass", USERNS_ONLY.format(
        name='"MongoDB Compass"', attach='"/usr/lib/mongodb-compass/MongoDB Compass"'))

    assert listed(tmp_path) == {"chrome", "MongoDB_Compass"}


def test_keeps_the_grant_when_any_alternative_path_exists(tmp_path: Path) -> None:
    d = setup(tmp_path)
    (tmp_path / "root" / "usr" / "bin" / "slirp4netns").write_text("")
    write(d, "slirp4netns", USERNS_ONLY.format(name="slirp4netns", attach="/usr/{,local/}bin/slirp4netns"))

    assert listed(tmp_path) == set()


def test_keeps_profiles_that_confine(tmp_path: Path) -> None:
    d = setup(tmp_path)
    write(d, "usr.sbin.rsyslogd", "profile rsyslogd /usr/sbin/rsyslogd {\n  /var/log/** rw,\n}\n")
    write(d, "confined-userns", "profile x /opt/x/x {\n  userns,\n  /tmp/** rw,\n}\n")

    assert listed(tmp_path) == set()


def test_keeps_profiles_whose_path_uses_variables(tmp_path: Path) -> None:
    d = setup(tmp_path)
    write(d, "vars", USERNS_ONLY.format(name="vars", attach="@{HOME}/bin/thing"))

    assert listed(tmp_path) == set()


def test_lists_nothing_once_the_profile_has_moved(tmp_path: Path) -> None:
    d = setup(tmp_path)
    write(d, "code", USERNS_ONLY.format(name="code", attach="/usr/share/code/bin/code"))
    assert listed(tmp_path) == {"code"}

    (d / "code").rename(tmp_path / "code.diverted")

    assert listed(tmp_path) == set()
