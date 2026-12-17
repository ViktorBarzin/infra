#!/usr/bin/env python3
"""Tests for devvm-cache-stats: dmsetup cache status -> Prometheus text."""
import importlib.machinery
import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
_loader = importlib.machinery.SourceFileLoader(
    "cache_stats", os.path.join(HERE, "devvm-cache-stats"))
_spec = importlib.util.spec_from_loader("cache_stats", _loader)
S = importlib.util.module_from_spec(_spec)
_loader.exec_module(S)

# Shape from the kernel's Documentation/admin-guide/device-mapper/cache.rst:
# name: start len cache <md block size> <used>/<total md blocks>
# <cache block size> <used>/<total cache blocks> <read hits> <read misses>
# <write hits> <write misses> <demotions> <promotions> <dirty> <#features>
# <features>* <#core args> <core args>* <policy> <#policy args> <args>*
# <metadata mode> <needs_check>
HEALTHY = ("ubuntu--vg-ubuntu--lv: 0 683663360 cache 8 1201/8192 128 "
           "40960/524288 9000 1000 300 700 5 41000 0 2 metadata2 writethrough 2 "
           "migration_threshold 2048 smq 0 rw -\n")
FAILED = "ubuntu--vg-ubuntu--lv: 0 683663360 cache Fail\n"


class Parse(unittest.TestCase):
    def test_counters_and_occupancy(self):
        text = S.render(HEALTHY)
        self.assertIn('devvm_cache_read_hits_total{device="ubuntu--vg-ubuntu--lv"} 9000', text)
        self.assertIn('devvm_cache_read_misses_total{device="ubuntu--vg-ubuntu--lv"} 1000', text)
        self.assertIn('devvm_cache_write_hits_total{device="ubuntu--vg-ubuntu--lv"} 300', text)
        self.assertIn('devvm_cache_write_misses_total{device="ubuntu--vg-ubuntu--lv"} 700', text)
        self.assertIn('devvm_cache_promotions_total{device="ubuntu--vg-ubuntu--lv"} 41000', text)
        self.assertIn('devvm_cache_dirty_blocks{device="ubuntu--vg-ubuntu--lv"} 0', text)
        # 128 sectors of 512 bytes = 64 KiB blocks; 40960 of 524288 in use.
        self.assertIn('devvm_cache_block_bytes{device="ubuntu--vg-ubuntu--lv"} 65536', text)
        self.assertIn('devvm_cache_used_blocks{device="ubuntu--vg-ubuntu--lv"} 40960', text)
        self.assertIn('devvm_cache_total_blocks{device="ubuntu--vg-ubuntu--lv"} 524288', text)
        self.assertIn('devvm_cache_writethrough{device="ubuntu--vg-ubuntu--lv"} 1', text)
        self.assertIn('devvm_cache_failed{device="ubuntu--vg-ubuntu--lv"} 0', text)

    def test_a_failed_cache_is_reported_not_dropped(self):
        text = S.render(FAILED)
        self.assertIn('devvm_cache_failed{device="ubuntu--vg-ubuntu--lv"} 1', text)
        self.assertNotIn("devvm_cache_read_hits_total", text)

    def test_needs_check_or_read_only_metadata_counts_as_failed(self):
        ro = HEALTHY.replace(" rw -", " ro needs_check")
        self.assertIn('devvm_cache_failed{device="ubuntu--vg-ubuntu--lv"} 1', S.render(ro))

    def test_no_cache_device_still_writes_a_heartbeat(self):
        text = S.render("No devices found\n")
        self.assertIn("devvm_cache_devices 0", text)
        self.assertNotIn("devvm_cache_failed{", text)


class SsdBytes(unittest.TestCase):
    """Bytes written to the SSD virtual disk, found by its serial, so the
    wear-budget alert never depends on which sdX hot-plug assigned."""

    def setUp(self):
        import tempfile
        self.root = tempfile.mkdtemp()
        byid = os.path.join(self.root, "dev", "disk", "by-id")
        os.makedirs(byid)
        os.makedirs(os.path.join(self.root, "dev", "sdc"), exist_ok=True)
        os.symlink("../../sdc", os.path.join(byid, "scsi-0QEMU_QEMU_HARDDISK_devvm-cache"))
        blk = os.path.join(self.root, "sys", "block", "sdc")
        os.makedirs(blk)
        # /sys/block/<dev>/stat: field 7 is sectors written.
        with open(os.path.join(blk, "stat"), "w") as fh:
            fh.write("    100 0 800 10 200 0 4096 20 0 30 30 0 0 0 0 0 0\n")

    def test_written_bytes_follow_the_serial(self):
        text = S.render(HEALTHY, root=self.root)
        self.assertIn('devvm_cache_ssd_written_bytes_total{disk="sdc"} 2097152', text)

    def test_a_missing_disk_is_simply_absent(self):
        text = S.render(HEALTHY, root="/nonexistent")
        self.assertNotIn("devvm_cache_ssd_written_bytes_total", text)
        self.assertIn("devvm_cache_last_run_timestamp_seconds", text)


if __name__ == "__main__":
    unittest.main()
