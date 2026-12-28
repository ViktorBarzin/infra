<?php
/*
 * Turn logging of OPNsense's automatic pass rules on or off, idempotently. Used by
 * tasks/opnsense/syslog.yml. OPNsense 26.7 keeps this in the legacy config key
 * syslog/nologdefaultpass (set = do not log), which no API exposes.
 * argv: on|off, check|apply. Prints "changed: ..." or "unchanged".
 */
require_once 'config.inc';
require_once 'util.inc';

use OPNsense\Core\Config;

[$self, $want, $mode] = array_pad($argv, 3, '');
if (!in_array($want, ['on', 'off'], true)) {
    echo "error: first argument must be on or off\n";
    exit(1);
}
$cfg = Config::getInstance()->object();
$cur = isset($cfg->syslog->nologdefaultpass) ? 'off' : 'on';
if ($cur === $want) {
    echo "unchanged\n";
    exit(0);
}
echo "changed: default pass logging $cur -> $want\n";
if ($mode !== 'apply') {
    exit(0);
}
if ($want === 'off') {
    $cfg->syslog->nologdefaultpass = '1';
} else {
    unset($cfg->syslog->nologdefaultpass);
}
Config::getInstance()->save();
exec('/usr/local/sbin/configctl filter reload 2>&1', $out, $rc);
if ($rc !== 0) {
    echo "error: filter reload failed: " . implode(' ', $out) . "\n";
    exit(1);
}
