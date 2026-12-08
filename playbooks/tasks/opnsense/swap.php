<?php
/*
 * Turn on OPNsense's swap file (System > Settings > Miscellaneous, config.xml
 * system/use_swap_file), make it 4 GB, and activate it without a reboot,
 * idempotently. Used by tasks/opnsense/swap.yml.
 * argv: check|apply. Prints "changed: ..." or "unchanged".
 *
 * Why: a Suricata rule reload briefly holds two copies of the detection engine
 * (about 1 GB more), which left under 200 MB free on the 8 GB VM with no swap
 * (2026-11-11). Swap absorbs that, so reloads and restarts need no quiet hour.
 * The stock 2 GB filled up by 2026-12-05 (Suricata's idle pages plus a growing
 * tailscaled), which left no room for the next reload, so the file is 4 GB.
 *
 * Size: the boot script /usr/local/etc/rc.subr.d/swapon creates /usr/swap0 at
 * 2048 MB only when the file is missing and otherwise swaps on the file as it
 * is, so a 4 GB file stays 4 GB across reboots and upgrades. The config value
 * stays 2048, the value the GUI writes; only its presence matters.
 *
 * Resizing never runs without swap: FreeBSD's swapoff refuses (ENOMEM) unless
 * free RAM plus free space on the other swap devices holds the device's pages,
 * and this VM keeps most of its spare memory as inactive, not free. So the
 * resize first adds a temporary swap file on md97, then moves md98 to a new
 * 4 GB /usr/swap0, then drops the temporary file.
 */
require_once 'config.inc';
require_once 'util.inc';

use OPNsense\Core\Config;

const SWAP_FILE = '/usr/swap0';
const SWAP_DEV = 'md98';
const SWAP_MB = 4096;
const TMP_FILE = '/usr/swap0.tmp';
const TMP_DEV = 'md97';

function run(string $cmd): array
{
    exec($cmd . ' 2>&1', $out, $rc);
    return [$rc, implode(' ', $out)];
}

function fail(string $msg): void
{
    echo "error: {$msg}\n";
    exit(1);
}

/* Size in MiB of an active swap device, from swapinfo; 0 when not swapped on. */
function active_mb(string $dev): int
{
    exec('/usr/sbin/swapinfo -m 2>/dev/null', $out);
    foreach ($out as $line) {
        $f = preg_split('/\s+/', trim($line));
        if ($f[0] === "/dev/{$dev}") {
            return (int)$f[1];
        }
    }
    return 0;
}

function used_mb(string $dev): int
{
    exec('/usr/sbin/swapinfo -m 2>/dev/null', $out);
    foreach ($out as $line) {
        $f = preg_split('/\s+/', trim($line));
        if ($f[0] === "/dev/{$dev}") {
            return (int)$f[2];
        }
    }
    return 0;
}

function file_mb(string $path): int
{
    clearstatcache();
    return is_file($path) ? intdiv(filesize($path), 1048576) : 0;
}

function make_file(string $path, int $mb): void
{
    [$rc, $out] = run("/bin/dd if=/dev/zero of={$path} bs=1m count={$mb}");
    if ($rc !== 0 || file_mb($path) !== $mb) {
        fail("could not write {$path}: {$out}");
    }
    chmod($path, 0600);
}

function swap_on(string $path, string $dev): void
{
    [$rc, $out] = run("/sbin/mdconfig -a -t vnode -f {$path} -u {$dev}");
    if ($rc !== 0) {
        fail("mdconfig {$dev}: {$out}");
    }
    [$rc, $out] = run("/sbin/swapon /dev/{$dev}");
    if ($rc !== 0) {
        fail("swapon {$dev}: {$out}");
    }
}

function swap_off(string $dev): void
{
    [$rc, $out] = run("/sbin/swapoff /dev/{$dev}");
    if ($rc !== 0) {
        fail("swapoff {$dev}: {$out}");
    }
    [$rc, $out] = run("/sbin/mdconfig -d -u {$dev}");
    if ($rc !== 0) {
        fail("mdconfig -d {$dev}: {$out}");
    }
}

$mode = $argv[1] ?? 'check';
$cfg = Config::getInstance()->object();
$diff = [];
if ((string)$cfg->system->use_swap_file !== '2048') {
    $diff[] = "use_swap_file: '" . (string)$cfg->system->use_swap_file . "' -> '2048'";
}
$active = active_mb(SWAP_DEV);
if ($active === 0) {
    $diff[] = 'swap file not active';
} elseif ($active !== SWAP_MB) {
    $diff[] = "swap file {$active} MB -> " . SWAP_MB . ' MB';
}
if (active_mb(TMP_DEV) > 0 || is_file(TMP_FILE)) {
    $diff[] = 'temporary swap file left from an earlier resize';
}
if (empty($diff)) {
    echo "unchanged\n";
    exit(0);
}
echo "changed: " . implode('; ', $diff) . "\n";
if ($mode !== 'apply') {
    exit(0);
}

if ((string)$cfg->system->use_swap_file !== '2048') {
    $cfg->system->use_swap_file = '2048';
    Config::getInstance()->save();
}

if ($active !== 0 && $active !== SWAP_MB) {
    // Room for the temporary file plus the new one, less the old one, plus 1 GB.
    $tmp_mb = used_mb(SWAP_DEV) + 512;
    $free_mb = intdiv((int)disk_free_space('/usr'), 1048576);
    $need_mb = $tmp_mb + SWAP_MB - file_mb(SWAP_FILE) + 1024;
    if ($free_mb < $need_mb) {
        fail("resize needs {$need_mb} MB free on /usr, has {$free_mb} MB");
    }
    if (active_mb(TMP_DEV) === 0) {
        @unlink(TMP_FILE);
        make_file(TMP_FILE, $tmp_mb);
        swap_on(TMP_FILE, TMP_DEV);
    }
    swap_off(SWAP_DEV);
    unlink(SWAP_FILE);
    make_file(SWAP_FILE, SWAP_MB);
    swap_on(SWAP_FILE, SWAP_DEV);
    $active = active_mb(SWAP_DEV);
} elseif ($active === 0) {
    // An interrupted resize can leave md98 attached but not swapped on.
    [$attached] = run('/sbin/mdconfig -l -u ' . SWAP_DEV);
    if ($attached === 0) {
        [$rc, $out] = run('/sbin/mdconfig -d -u ' . SWAP_DEV);
        if ($rc !== 0) {
            fail("mdconfig -d " . SWAP_DEV . ": {$out}");
        }
    }
    // The same script OPNsense runs at boot: creates /usr/swap0 if missing and swaps on md98.
    if (file_mb(SWAP_FILE) !== SWAP_MB) {
        @unlink(SWAP_FILE);
        make_file(SWAP_FILE, SWAP_MB);
    }
    [, $out] = run('/bin/sh /usr/local/etc/rc.subr.d/swapon');
    $active = active_mb(SWAP_DEV);
    if ($active === 0) {
        fail("swap file did not activate: {$out}");
    }
}

// Drop the temporary swap once md98 can hold its pages.
if (active_mb(TMP_DEV) > 0) {
    swap_off(TMP_DEV);
}
@unlink(TMP_FILE);

if ($active !== SWAP_MB) {
    fail("swap file is {$active} MB after the change, want " . SWAP_MB);
}
