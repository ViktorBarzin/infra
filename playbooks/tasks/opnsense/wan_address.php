<?php
/*
 * Set the WAN interface's IPv4 address and prefix length in config.xml,
 * idempotently. Used by tasks/opnsense/interfaces.yml. OPNsense 26.7 has no
 * API for interface addresses.
 * argv: address, prefix length, check|apply. Prints "changed: ..." or
 * "unchanged".
 *
 * An IP alias (virtual IP) on WAN with the new address is dropped in the same
 * write: ADR-0049 staged 172.31.255.2/30 as an alias beside 192.168.1.2/24,
 * and the address must never be absent between the two steps. After the save
 * the interface is reconfigured (configctl interface reconfigure wan, as the
 * GUI's apply does), which flushes and re-adds its addresses; the virtual IPs
 * are then reapplied and the filter reloaded.
 */
require_once 'config.inc';
require_once 'util.inc';

use OPNsense\Core\Config;

[$self, $addr, $bits, $mode] = array_pad($argv, 4, '');
if (!is_ipaddrv4($addr) || !ctype_digit($bits) || (int)$bits < 1 || (int)$bits > 32) {
    echo "error: bad address or prefix '$addr/$bits'\n";
    exit(1);
}
$cfg = Config::getInstance()->object();
$wan = $cfg->interfaces->wan;
$cur = (string)$wan->ipaddr . '/' . (string)$wan->subnet;
$want = "$addr/$bits";
$aliases = [];
if (isset($cfg->virtualip)) {
    foreach ($cfg->virtualip->vip as $vip) {
        if ((string)$vip->interface === 'wan' && (string)$vip->mode === 'ipalias' && (string)$vip->subnet === $addr) {
            $aliases[] = $vip;
        }
    }
}
if ($cur === $want && empty($aliases)) {
    echo "unchanged\n";
    exit(0);
}
$msg = [];
if ($cur !== $want) {
    $msg[] = "wan $cur -> $want";
}
if (!empty($aliases)) {
    $msg[] = "virtual IP $addr dropped";
}
echo "changed: " . implode('; ', $msg) . "\n";
if ($mode !== 'apply') {
    exit(0);
}
foreach ($aliases as $vip) {
    $node = dom_import_simplexml($vip);
    $node->parentNode->removeChild($node);
}
$wan->ipaddr = $addr;
$wan->subnet = $bits;
Config::getInstance()->save();
// configctl exits 0 even when configd refuses an action, so read its output.
foreach (['interface reconfigure wan', 'interface vip configure', 'filter reload'] as $action) {
    $out = [];
    exec('/usr/local/sbin/configctl ' . $action . ' 2>&1', $out, $rc);
    if ($rc !== 0 || strpos(implode(' ', $out), 'Action not allowed') !== false) {
        echo "error: configctl $action failed: " . implode(' ', $out) . "\n";
        exit(1);
    }
}
exec('/sbin/ifconfig ' . escapeshellarg((string)$wan->if) . ' inet', $ifc);
$ifc = implode("\n", $ifc);
if (strpos($ifc, "inet $addr ") === false) {
    echo "error: $addr is not on the WAN device after the reconfigure\n";
    exit(1);
}
