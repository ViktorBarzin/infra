"""Tests for idle_watchdog.sh (sleep.idle-stop) and entrypoint.sh's install
step (build.pinned-viber). A fake curl on PATH stands in for the API server.
"""

from __future__ import annotations

import hashlib
import os
import subprocess
import time
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
WATCHDOG = HERE / "idle_watchdog.sh"
ENTRYPOINT = HERE / "entrypoint.sh"

FAKE_CURL = """#!/bin/bash
# Records the arguments and the header files curl was given.
out="$FAKE_CURL_LOG"
for a in "$@"; do
  case "$a" in
    @*) printf 'HEADERFILE:%s\\n' "$(cat "${a#@}")" >> "$out" ;;
    *) printf 'ARG:%s\\n' "$a" >> "$out" ;;
  esac
done
echo END >> "$out"
"""


def _fake_bin(tmp: Path) -> Path:
    bin_dir = tmp / "bin"
    bin_dir.mkdir()
    curl = bin_dir / "curl"
    curl.write_text(FAKE_CURL)
    curl.chmod(0o755)
    return bin_dir


def _watchdog(
    tmp: Path, *, idle_age_s: float | None, token: bool, args: tuple[str, ...] = ()
) -> tuple[subprocess.Popen[bytes], Path, Path]:
    run = tmp / "run"
    run.mkdir()
    sa = tmp / "sa"
    sa.mkdir()
    if token:
        (sa / "token").write_text("test-token")
        (sa / "ca.crt").write_text("ca")
    if idle_age_s is not None:
        mark = run / "last-call"
        mark.touch()
        past = time.time() - idle_age_s
        os.utime(mark, (past, past))
    log = tmp / "curl.log"
    env = {
        "PATH": f"{_fake_bin(tmp)}:/usr/bin:/bin",
        "FAKE_CURL_LOG": str(log),
        "VIBER_RUN_DIR": str(run),
        "VIBER_SA_DIR": str(sa),
        "VIBER_WATCHDOG_INTERVAL_SECONDS": "0.1",
        "VIBER_IDLE_MINUTES": "30",
        "POD_NAMESPACE": "viber",
        "VIBER_STATEFULSET": "viber-test",
        "KUBERNETES_SERVICE_HOST": "10.96.0.1",
        "KUBERNETES_SERVICE_PORT": "443",
    }
    proc = subprocess.Popen(
        ["bash", str(WATCHDOG), *args],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return proc, log, run


def _stop(proc: subprocess.Popen[bytes]) -> str:
    proc.terminate()
    _, err = proc.communicate(timeout=5)
    return err.decode()


def test_idle_pod_patches_its_own_statefulset_scale_to_zero__sleep_idle_stop(
    tmp_path: Path,
) -> None:
    proc, log, _ = _watchdog(tmp_path, idle_age_s=31 * 60, token=True)
    deadline = time.time() + 5
    while not log.exists() and time.time() < deadline:
        time.sleep(0.05)
    _stop(proc)
    calls = log.read_text()
    assert (
        "ARG:https://10.96.0.1:443/apis/apps/v1/namespaces/viber/statefulsets/viber-test/scale"
        in calls
    )
    assert "ARG:PATCH" in calls
    assert 'ARG:{"spec":{"replicas":0}}' in calls
    assert "ARG:Content-Type: application/merge-patch+json" in calls
    assert "HEADERFILE:Authorization: Bearer test-token" in calls
    assert "test-token" not in "".join(
        line for line in calls.splitlines() if line.startswith("ARG:")
    )


def test_recent_call_keeps_the_pod_up__sleep_idle_stop(tmp_path: Path) -> None:
    proc, log, _ = _watchdog(tmp_path, idle_age_s=29 * 60, token=True)
    time.sleep(0.8)
    assert proc.poll() is None
    _stop(proc)
    assert not log.exists()


def test_missing_mark_counts_as_just_started__sleep_idle_stop(tmp_path: Path) -> None:
    proc, log, run = _watchdog(tmp_path, idle_age_s=None, token=True)
    time.sleep(0.8)
    _stop(proc)
    assert (run / "last-call").exists()
    assert not log.exists()


def test_without_a_token_it_logs_once_and_keeps_running__sleep_idle_stop(
    tmp_path: Path,
) -> None:
    proc, log, _ = _watchdog(tmp_path, idle_age_s=31 * 60, token=False)
    time.sleep(0.8)
    assert proc.poll() is None
    err = _stop(proc)
    assert err.count("no ServiceAccount token") == 1
    assert not log.exists()


def test_stop_now_patches_the_scale_at_once_and_exits__sleep_idle_stop(
    tmp_path: Path,
) -> None:
    proc, log, _ = _watchdog(tmp_path, idle_age_s=0, token=True, args=("--stop-now",))
    assert proc.wait(timeout=5) == 0
    calls = log.read_text()
    assert "ARG:PATCH" in calls
    assert 'ARG:{"spec":{"replicas":0}}' in calls


def test_stop_now_without_a_token_fails__sleep_idle_stop(tmp_path: Path) -> None:
    proc, log, _ = _watchdog(tmp_path, idle_age_s=0, token=False, args=("--stop-now",))
    assert proc.wait(timeout=5) == 1
    assert not log.exists()


# --- entrypoint install step ----------------------------------------------------------


def _fake_deb(tmp: Path) -> Path:
    root = tmp / "debroot"
    (root / "DEBIAN").mkdir(parents=True)
    (root / "DEBIAN" / "control").write_text(
        "Package: fake-viber\nVersion: 1.0\nArchitecture: amd64\n"
        "Maintainer: test <test@example.org>\nDescription: test\n"
    )
    viber = root / "opt" / "viber" / "Viber"
    viber.parent.mkdir(parents=True)
    viber.write_text("#!/bin/sh\n")
    viber.chmod(0o755)
    deb = tmp / "viber.deb"
    subprocess.run(
        ["dpkg-deb", "--build", str(root), str(deb)], check=True, capture_output=True
    )
    return deb


def _install(tmp: Path, deb: Path, sha: str) -> subprocess.CompletedProcess[str]:
    home = tmp / "home"
    home.mkdir(exist_ok=True)
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(home),
        "VIBER_VERSION": "1.0",
        "VIBER_DEB_URL": deb.as_uri(),
        "VIBER_DEB_SHA256": sha,
    }
    return subprocess.run(
        ["bash", "-c", f'source "{ENTRYPOINT}"; install_viber'],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


@pytest.mark.skipif(not Path("/usr/bin/dpkg-deb").exists(), reason="needs dpkg-deb")
def test_checksum_mismatch_stops_the_pod__build_pinned_viber(tmp_path: Path) -> None:
    deb = _fake_deb(tmp_path)
    proc = _install(tmp_path, deb, "0" * 64)
    assert proc.returncode == 1
    assert "checksum mismatch" in proc.stderr
    pkg_root = tmp_path / "home" / "viber-pkg"
    assert not (pkg_root / "1.0").exists()
    assert not (pkg_root / ".download.deb").exists()


@pytest.mark.skipif(not Path("/usr/bin/dpkg-deb").exists(), reason="needs dpkg-deb")
@pytest.mark.parametrize("stopped", [True, False])
def test_failed_install_stops_the_account_instead_of_looping__build_pinned_viber_sleep_idle_stop(
    tmp_path: Path, stopped: bool
) -> None:
    """A checksum mismatch asks the watchdog to scale the account to 0 and then
    parks, so the kubelet does not restart it into another download. Without
    a working stop it exits 1 as before."""
    deb = _fake_deb(tmp_path)
    marker = tmp_path / "stop-called"
    fake = tmp_path / "fake_watchdog.sh"
    fake.write_text(
        f'#!/bin/bash\necho "$@" > "{marker}"\nexit {0 if stopped else 1}\n'
    )
    fake.chmod(0o755)
    home = tmp_path / "home"
    home.mkdir()
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(home),
        "VIBER_VERSION": "1.0",
        "VIBER_DEB_URL": deb.as_uri(),
        "VIBER_DEB_SHA256": "0" * 64,
        "VIBER_WATCHDOG": str(fake),
        "VIBER_PARK_CMD": "echo parked",
    }
    proc = subprocess.run(
        ["bash", "-c", f'source "{ENTRYPOINT}"; install_viber || on_install_failure'],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert marker.read_text().strip() == "--stop-now"
    if stopped:
        assert proc.returncode == 0
        assert proc.stdout.strip() == "parked"
    else:
        assert proc.returncode == 1


@pytest.mark.skipif(not Path("/usr/bin/dpkg-deb").exists(), reason="needs dpkg-deb")
def test_pinned_build_is_unpacked_once_and_the_deb_deleted__build_pinned_viber(
    tmp_path: Path,
) -> None:
    deb = _fake_deb(tmp_path)
    sha = hashlib.sha256(deb.read_bytes()).hexdigest()
    old = tmp_path / "home" / "viber-pkg" / "0.9"
    old.mkdir(parents=True)
    proc = _install(tmp_path, deb, sha)
    assert proc.returncode == 0, proc.stderr
    pkg_root = tmp_path / "home" / "viber-pkg"
    assert (pkg_root / "1.0" / "opt" / "viber" / "Viber").is_file()
    assert sorted(p.name for p in pkg_root.iterdir()) == ["1.0"]
    # Second start: the unpacked build is reused, nothing is downloaded.
    deb.unlink()
    again = _install(tmp_path, deb, sha)
    assert again.returncode == 0, again.stderr
    assert "downloading" not in again.stderr


# --- key shim ---------------------------------------------------------------------------

SHIM_PROBE = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
int main(int argc, char **argv) {
    if (getenv("PROBE_DUMPABLE")) { printf("dumpable=%d\n", prctl(PR_GET_DUMPABLE)); return 0; }
    /* Copies built at run time so the compiler cannot fold them away. */
    char src[256], dst[256];
    for (int i = 1; i < argc; i++) {
        /* PROBE_NO_NUL copies the bare statement, as a length-counted string would. */
        size_t n = strlen(argv[i]) + (getenv("PROBE_NO_NUL") ? 0 : 1);
        memcpy(src, argv[i], n);
        void *(*volatile copy)(void *, const void *, size_t) = memcpy;
        copy(dst, src, n);
        if (memcmp(dst, src, n) != 0) return 2;
    }
    puts("copied");
    return 0;
}
"""


@pytest.fixture(scope="module")
def shim(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, Path]:
    if not Path("/usr/bin/cc").exists():
        pytest.skip("needs a C compiler")
    out = tmp_path_factory.mktemp("shim")
    so = out / "hexkey_shim.so"
    subprocess.run(
        [
            "cc",
            "-O2",
            "-shared",
            "-fPIC",
            "-fno-builtin",
            "-fno-tree-loop-distribute-patterns",
            "-o",
            str(so),
            str(HERE / "hexkey_shim.c"),
            "-ldl",
        ],
        check=True,
    )
    probe_c = out / "probe.c"
    probe_c.write_text(SHIM_PROBE)
    probe = out / "probe"
    subprocess.run(
        ["cc", "-O0", "-fno-builtin", "-o", str(probe), str(probe_c)], check=True
    )
    return so, probe


def _run_probe(
    shim: tuple[Path, Path], key_file: Path, *bufs: str, no_nul: bool = False
) -> str:
    so, probe = shim
    env = {
        "PATH": "/usr/bin:/bin",
        "LD_PRELOAD": str(so),
        "VIBER_KEY_FILE": str(key_file),
    }
    if no_nul:
        env["PROBE_NO_NUL"] = "1"
    proc = subprocess.run(
        [str(probe), *bufs], env=env, capture_output=True, text=True, check=True
    )
    return proc.stdout + proc.stderr


def test_shim_writes_the_first_key_statement_once_mode_600__key_memory_only(
    shim: tuple[Path, Path], tmp_path: Path
) -> None:
    key_file = tmp_path / "key"
    first = "PRAGMA hexkey='" + "a1" * 32 + "';"
    second = "PRAGMA hexkey='" + "b2" * 32 + "';"
    out = _run_probe(shim, key_file, "PRAGMA hexkey='%1'", "hello", first, second)
    assert out == "copied\n"  # forwards every call, prints nothing of its own
    assert key_file.read_bytes().rstrip(b"\x00") == first.encode()
    assert key_file.stat().st_mode & 0o777 == 0o600
    assert sorted(p.name for p in tmp_path.iterdir()) == ["key"]


def test_shim_makes_viber_not_dumpable__key_memory_only(
    shim: tuple[Path, Path], tmp_path: Path
) -> None:
    so, probe = shim
    env = {
        "PATH": "/usr/bin:/bin",
        "LD_PRELOAD": str(so),
        "PROBE_DUMPABLE": "1",
        "VIBER_KEY_FILE": str(tmp_path / "key"),
    }
    out = subprocess.run(
        [str(probe)], env=env, capture_output=True, text=True, check=True
    )
    assert out.stdout.strip() == "dumpable=0"


@pytest.mark.parametrize("tail", ["'", "';"])
def test_shim_catches_the_bare_statement_without_a_nul__key_memory_only(
    shim: tuple[Path, Path], tmp_path: Path, tail: str
) -> None:
    key_file = tmp_path / "key"
    stmt = "PRAGMA hexkey='" + "d4" * 32 + tail  # 80 or 81 bytes, no terminator
    _run_probe(shim, key_file, stmt, no_nul=True)
    assert key_file.read_bytes().rstrip(b"\x00") == stmt.encode()


def test_shim_ignores_buffers_without_a_full_key__key_memory_only(
    shim: tuple[Path, Path], tmp_path: Path
) -> None:
    key_file = tmp_path / "key"
    _run_probe(
        shim,
        key_file,
        "PRAGMA hexkey='%1'",
        "hexkey='" + "c3" * 32 + "' without the pragma word" + "." * 20,
        "PRAGMA hexkey='" + "zz" * 32 + "'",
    )
    assert not key_file.exists()
