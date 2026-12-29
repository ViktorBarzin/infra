#!/usr/bin/env python3
"""Tests for ghost_reconcile's leftover pass. Zero-dependency: `python3 ghost_reconcile_test.py`.

Volume ids and handles have the shapes the live Proxmox API and Proxmox CSI
return (2026-12-29).
"""
import sys

from ghost_reconcile import leftover_metrics, leftover_volumes

KEPT = "vm-9999-pvc-3b4a4634-312e-46de-ad75-2e992eca313c"
GONE = "vm-9999-pvc-15737aa8-ea2a-464f-ae65-9588a1c1ecfa"
HANDLES = [
    "pve/pve/sas-lvm/" + KEPT,
    "pve/pve/local-lvm/vm-9999-pvc-02975449-b59c-472c-819f-6d5347172cad",
    "nfs-server#/srv/nfs/some-share##",  # an NFS PV: never matches a volume
    "",  # a PV without a CSI source
]


def test_a_volume_no_pv_names_is_a_leftover():
    volids = ["sas-lvm:" + KEPT, "sas-lvm:" + GONE]
    assert leftover_volumes(volids, HANDLES) == [("sas-lvm", GONE)]


def test_every_volume_named_by_a_pv_is_clean():
    volids = ["sas-lvm:" + KEPT, "local-lvm:vm-9999-pvc-02975449-b59c-472c-819f-6d5347172cad"]
    assert leftover_volumes(volids, HANDLES) == []


def test_snapshots_are_not_leftovers():
    volids = [
        "sas-lvm:" + GONE + "_snap_20261228_1433",
        "local-lvm:" + GONE + "_pre-renovate-20261229",
        "sas-lvm:" + KEPT + "_snap_20261226_1253",
    ]
    assert leftover_volumes(volids, HANDLES) == []


def test_vm_disks_are_ignored():
    assert leftover_volumes(["local-lvm:vm-201-disk-0", "ssd:base-9000-disk-0"], HANDLES) == []


def test_the_storage_must_match_too():
    # A PV names the volume on sas-lvm; one of the same name on local-lvm
    # (left behind by a copy between pools) is still a leftover.
    assert leftover_volumes(["local-lvm:" + KEPT], HANDLES) == [("local-lvm", KEPT)]


def test_metrics_list_the_count_and_each_leftover():
    body = leftover_metrics([("sas-lvm", GONE), ("ssd", KEPT)], 1798560000)
    lines = body.splitlines()
    assert "csi_leftover_volumes 2" in lines, body
    assert 'csi_leftover_volume{storage="sas-lvm",volume="%s"} 1' % GONE in lines, body
    assert 'csi_leftover_volume{storage="ssd",volume="%s"} 1' % KEPT in lines, body
    assert "csi_leftover_volumes_last_check 1798560000" in lines, body
    assert body.endswith("\n")


def test_metrics_with_no_leftovers_report_zero():
    body = leftover_metrics([], 1798560000)
    assert "csi_leftover_volumes 0" in body.splitlines(), body
    assert "csi_leftover_volume{" not in body, body


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print("ok   " + name)
            except AssertionError as e:
                failed += 1
                print("FAIL %s: %s" % (name, e))
    print("all passed" if not failed else "%d failed" % failed)
    sys.exit(1 if failed else 0)
