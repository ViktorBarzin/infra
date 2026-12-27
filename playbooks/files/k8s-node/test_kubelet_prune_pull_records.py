"""Tests for kubelet-prune-pull-records, run with a fake crictl.

    python3 -m pytest playbooks/files/k8s-node/test_kubelet_prune_pull_records.py

A record missing for an image that is still on the node makes the kubelet
treat the image as preloaded and skip the credential check, so these tests
pin down that the script never deletes such a record.
"""

import hashlib
import os
import subprocess
from pathlib import Path

HERE = Path(__file__).parent
SCRIPT = HERE / "kubelet-prune-pull-records"

PRESENT = ["sha256:" + "a" * 64, "sha256:" + "b" * 64]
GONE = ["sha256:" + "c" * 64, "sha256:" + "d" * 64]


def record_name(image_id: str) -> str:
    # The kubelet's cacheFilename: "sha256-" + hex sha256 of the image ID.
    return "sha256-" + hashlib.sha256(image_id.encode()).hexdigest()


def setup(tmp_path: Path, crictl_body: str) -> tuple[Path, dict[str, str]]:
    pulled = tmp_path / "pulled"
    pulled.mkdir()
    for image_id in PRESENT + GONE:
        (pulled / record_name(image_id)).write_text(f'{{"imageRef":"{image_id}"}}')
    (pulled / (record_name(GONE[0]) + ".tmp")).write_text("partial write")
    (pulled / "unrelated").write_text("not a record")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    crictl = bin_dir / "crictl"
    crictl.write_text("#!/bin/sh\n" + crictl_body)
    crictl.chmod(0o755)
    env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", KUBELET_PULLED_DIR=str(pulled))
    return pulled, env


def run(env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run([str(SCRIPT)], env=env, capture_output=True, text=True, check=False)


def names(pulled: Path) -> set[str]:
    return {p.name for p in pulled.iterdir()}


def test_deletes_only_records_of_images_no_longer_on_the_node(tmp_path: Path) -> None:
    listing = "\n".join(PRESENT + [PRESENT[0]])  # crictl repeats an ID per tag
    pulled, env = setup(tmp_path, f"printf '%s\\n' '{listing}'\n")
    before = names(pulled)

    result = run(env)

    assert result.returncode == 0, result.stderr
    assert names(pulled) == before - {record_name(i) for i in GONE}
    assert "pruned 2 of 4" in result.stdout


def test_keeps_everything_when_crictl_fails(tmp_path: Path) -> None:
    pulled, env = setup(tmp_path, "echo 'connection refused' >&2\nexit 1\n")
    before = names(pulled)

    result = run(env)

    assert result.returncode == 0
    assert names(pulled) == before


def test_keeps_everything_when_no_images_are_listed(tmp_path: Path) -> None:
    pulled, env = setup(tmp_path, "exit 0\n")
    before = names(pulled)

    assert run(env).returncode == 0
    assert names(pulled) == before


def test_keeps_everything_when_a_line_is_not_an_image_id(tmp_path: Path) -> None:
    pulled, env = setup(tmp_path, f"printf '%s\\n' '{PRESENT[0]}' 'IMAGE ID'\n")
    before = names(pulled)

    assert run(env).returncode == 0
    assert names(pulled) == before


def test_does_nothing_without_a_records_directory(tmp_path: Path) -> None:
    _, env = setup(tmp_path, "exit 1\n")
    env["KUBELET_PULLED_DIR"] = str(tmp_path / "missing")

    assert run(env).returncode == 0
