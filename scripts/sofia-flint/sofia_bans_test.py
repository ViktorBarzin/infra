"""The Sofia Flint's block lists: `scripts/sofia-flint/sofia-bans.sh`.

The script downloads the CrowdSec ban list and the Feodo Tracker list and
swaps them into ipsets. A download that fails, or holds fewer than half the
entries a set has now, must leave the set as it is: the sets are the
perimeter firewall's bans, and an empty answer must not lift them.

These tests run the real script under dash with stand-ins for `curl`,
`ipset` and `logger`. The `ipset` stand-in keeps each set's size in a file
and records every call, so nothing touches the network or the firewall.
"""

from __future__ import annotations

import shutil
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "sofia-bans.sh"
BUSYBOX = shutil.which("busybox")
DASH = shutil.which("dash")

BAN_LIST = "1.116.190.153\n1.12.48.0/24\n2001:db8::7\n2a01:4f8::/64\n"


@dataclass
class Flint:
    root: Path
    log: Path
    env: dict[str, str]

    def answer(self, body: str, code: str = "200") -> None:
        (self.root / "reply").write_text(body)
        self.env["CURL_CODE"] = code

    def has(self, ipset_name: str, entries: int) -> None:
        (self.root / "sets" / ipset_name).write_text(str(entries))

    def calls(self, tool: str) -> list[str]:
        if not self.log.exists():
            return []
        prefix = tool + " "
        return [line[len(prefix):] for line in self.log.read_text().splitlines() if line.startswith(prefix)]

    def restored(self) -> list[str]:
        return (self.root / "restored").read_text().splitlines() if (self.root / "restored").exists() else []

    def run(self, *args: str) -> subprocess.CompletedProcess[str]:
        assert DASH is not None
        return subprocess.run([DASH, str(SCRIPT), *args], env=self.env, capture_output=True, text=True, timeout=20)


def _stub(bin_dir: Path, name: str, body: str) -> None:
    path = bin_dir / name
    path.write_text("#!" + str(DASH) + "\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


@pytest.fixture
def flint(tmp_path: Path) -> Flint:
    if BUSYBOX is None or DASH is None:
        pytest.skip("busybox and dash are needed")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (tmp_path / "sets").mkdir()
    log = tmp_path / "calls.log"
    # curl: write $root/reply to the -o file, print the code.
    _stub(
        bin_dir,
        "curl",
        f'echo "curl $*" >> "{log}"\n'
        'out=; while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done\n'
        f'cp "{tmp_path}/reply" "$out"\nprintf %s "$CURL_CODE"\n',
    )
    # ipset: `list -t NAME` reports the size kept in sets/NAME; `restore`
    # saves its input; everything is recorded.
    _stub(
        bin_dir,
        "ipset",
        f'echo "ipset $*" >> "{log}"\n'
        'case "$1" in\n'
        f'list) [ -f "{tmp_path}/sets/$3" ] && echo "Number of entries: $(cat "{tmp_path}/sets/$3")" ;;\n'
        f'restore) cat >> "{tmp_path}/restored" ;;\n'
        "esac\nexit 0\n",
    )
    _stub(bin_dir, "logger", f'echo "logger $*" >> "{log}"\n')
    for tool in ("awk", "grep", "sed", "cat", "rm", "mv", "mkdir", "date", "cp", "printf", "tr"):
        (bin_dir / tool).symlink_to(BUSYBOX)
    env = {
        "PATH": str(bin_dir),
        "SOFIA_BANS_STATE": str(tmp_path / "state"),
        "SOFIA_BANS_PROM": str(tmp_path / "blocklists.prom"),
        "CURL_CODE": "200",
    }
    return Flint(root=tmp_path, log=log, env=env)


def test_a_good_ban_list_is_swapped_in_by_family(flint: Flint) -> None:
    flint.answer(BAN_LIST)
    assert flint.run("update", "ban").returncode == 0
    assert flint.restored() == [
        "add sofia_ban4_new 1.116.190.153",
        "add sofia_ban4_new 1.12.48.0/24",
        "add sofia_ban6_new 2001:db8::7",
        "add sofia_ban6_new 2a01:4f8::/64",
    ]
    assert "swap sofia_ban4_new sofia_ban4" in flint.calls("ipset")
    assert "swap sofia_ban6_new sofia_ban6" in flint.calls("ipset")
    assert (flint.root / "state" / "ban.ok").exists()


def test_a_failed_download_leaves_the_sets_alone(flint: Flint) -> None:
    flint.has("sofia_ban4", 14000)
    flint.answer("", code="503")
    assert flint.run("update", "ban").returncode == 1
    assert not any(c.startswith(("swap", "flush", "restore")) for c in flint.calls("ipset"))
    assert flint.calls("logger") == ["-t sofia-bans ban: download answered 503"]
    assert not (flint.root / "state" / "ban.ok").exists()


def test_a_list_under_half_the_set_is_refused(flint: Flint) -> None:
    # A cut-off answer: 2 IPv4 entries against 14,000 in the set.
    flint.has("sofia_ban4", 14000)
    flint.answer(BAN_LIST)
    assert flint.run("update", "ban").returncode == 1
    assert "swap sofia_ban4_new sofia_ban4" not in flint.calls("ipset")
    assert "-t sofia-bans sofia_ban4: refused 2 entries, the set has 14000" in flint.calls("logger")
    assert not (flint.root / "state" / "ban.ok").exists(), "a refused list is not a good download"


def test_lines_that_are_not_addresses_never_reach_ipset(flint: Flint) -> None:
    # Feodo's file starts with comments; a hostile line must not become a command.
    flint.answer("# Feodo Tracker\n#\n50.16.16.211\n1.2.3.4 -exist\nflush\n\n")
    assert flint.run("update", "feodo").returncode == 0
    assert flint.restored() == ["add sofia_feodo_new 50.16.16.211"]


def test_crlf_line_endings_are_read(flint: Flint) -> None:
    # Feodo Tracker serves its list with CRLF line endings.
    flint.answer("# Feodo Tracker\r\n50.16.16.211\r\n")
    assert flint.run("update", "feodo").returncode == 0
    assert flint.restored() == ["add sofia_feodo_new 50.16.16.211"]


def test_the_exporter_file_has_freshness_and_sizes(flint: Flint) -> None:
    flint.answer(BAN_LIST)
    flint.run("update", "ban")
    flint.has("sofia_ban4", 2)
    flint.has("sofia_ban6", 2)
    flint.run("update", "feodo")
    lines = (flint.root / "blocklists.prom").read_text().splitlines()
    assert any(line.startswith("fresh ban - ") for line in lines)
    assert "size sofia_ban4 ipv4 2" in lines
    assert "size sofia_ban6 ipv6 2" in lines


def test_c2_list_is_swapped_in_by_family(flint: Flint) -> None:
    flint.answer("50.16.16.211\n2001:db8::c2\n")
    assert flint.run("update", "c2").returncode == 0
    assert flint.restored() == ["add sofia_c2_new 50.16.16.211", "add sofia_c2_6_new 2001:db8::c2"]
    assert "swap sofia_c2_new sofia_c2" in flint.calls("ipset")
    assert "swap sofia_c2_6_new sofia_c2_6" in flint.calls("ipset")
    assert (flint.root / "state" / "c2.ok").exists()


def test_c2_decisions_that_expire_empty_the_set(flint: Flint) -> None:
    # The mirror answers an empty list with 404 and this body; the C2 blocks
    # have expired, so the set empties and the download counts as good.
    flint.has("sofia_c2", 4)
    flint.answer("no decisions available\n", code="404")
    assert flint.run("update", "c2").returncode == 0
    assert "swap sofia_c2_new sofia_c2" in flint.calls("ipset")
    assert flint.restored() == []
    assert (flint.root / "state" / "c2.ok").exists()


def test_other_c2_errors_leave_the_set_alone(flint: Flint) -> None:
    flint.has("sofia_c2", 4)
    flint.answer("Forbidden", code="403")
    assert flint.run("update", "c2").returncode == 1
    assert "swap sofia_c2_new sofia_c2" not in flint.calls("ipset")
    assert not (flint.root / "state" / "c2.ok").exists()


def test_a_404_for_the_ban_list_is_still_a_failure(flint: Flint) -> None:
    flint.has("sofia_ban4", 14000)
    flint.answer("no decisions available\n", code="404")
    assert flint.run("update", "ban").returncode == 1
    assert "swap sofia_ban4_new sofia_ban4" not in flint.calls("ipset")
