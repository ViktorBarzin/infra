<?php
/*
 * Set an assigned interface's static IPv6 address and prefix length in
 * config.xml, idempotently. Used by tasks/opnsense/wireguard.yml for opt2
 * (wg0). OPNsense 26.7 has no API for interface addresses.
 * argv: interface key (opt2), address, prefix length, check|apply. Prints
 * "changed: ..." or "unchanged".
 *
 * After the save the interface is reconfigured (configctl interface
 * reconfigure <key>, as the GUI's apply does), which flushes and re-adds its
 * addresses and clears IPv6's ifdisabled flag; the filter is then reloaded so
 * rules that name the interface's network see the new prefix.
 */
require_once 'config.inc';
require_once 'util.inc';

use OPNsense\Core\Config;

[$self, $key, $addr, $bits, $mode] = array_pad($argv, 5, '');
if (!preg_match('/^(lan|wan|opt[0-9]+)$/', $key) || !is_ipaddrv6($addr) || !ctype_digit($bits)
    || (int)$bits < 1 || (int)$bits > 128) {
    echo "error: bad arguments '$key' '$addr/$bits'\n";
    exit(1);
}
$cfg = Config::getInstance()->object();
if (!isset($cfg->interfaces->$key)) {
    echo "error: interface $key is not assigned\n";
    exit(1);
}
$if = $cfg->interfaces->$key;
$cur = (string)$if->ipaddrv6 . '/' . (string)$if->subnetv6;
$want = "$addr/$bits";
if ($cur === $want) {
    echo "unchanged\n";
    exit(0);
}
echo "changed: $key IPv6 $cur -> $want\n";
if ($mode !== 'apply') {
    exit(0);
}
$if->ipaddrv6 = $addr;
$if->subnetv6 = $bits;
Config::getInstance()->save();
// configctl exits 0 even when configd refuses an action, so read its output.
foreach (["interface reconfigure $key", 'filter reload'] as $action) {
    $out = [];
    exec('/usr/local/sbin/configctl ' . $action . ' 2>&1', $out, $rc);
    if ($rc !== 0 || strpos(implode(' ', $out), 'Action not allowed') !== false) {
        echo "error: configctl $action failed: " . implode(' ', $out) . "\n";
        exit(1);
    }
}
exec('/sbin/ifconfig ' . escapeshellarg((string)$if->if) . ' inet6', $ifc);
$ifc = implode("\n", $ifc);
if (strpos($ifc, "inet6 $addr ") === false || strpos($ifc, 'IFDISABLED') !== false) {
    echo "error: $addr is not usable on " . (string)$if->if . " after the reconfigure:\n$ifc\n";
    exit(1);
}
