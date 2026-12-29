# Nightly backup of the shared Windows machine's app data with restic (ADR-0056). Run as SYSTEM by
# the scheduled task \vm300\backup, installed by playbooks/vm300.yml.
#
# restic takes a Volume Shadow Copy first (--use-fs-snapshot), so open files
# copy cleanly.
# The repository is restic's rest-server on the Proxmox host in append-only
# mode: this machine can add snapshots but never delete them.
# The result goes to windows_exporter's textfile collector for the alerts.
$ErrorActionPreference = 'Stop'
$dir = 'C:\ProgramData\vm300-backup'
$prom = 'C:\Program Files\windows_exporter\textfile_inputs\vm300_backup.prom'
$log = "$dir\backup.log"

function Write-Metrics([int]$ok) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($ok) { Set-Content "$dir\last-success.txt" $now }
    $last = if (Test-Path "$dir\last-success.txt") { (Get-Content "$dir\last-success.txt" -Raw).Trim() } else { 0 }
    $text = @(
        '# HELP vm300_backup_last_run_timestamp_seconds When the nightly restic backup last ran.'
        '# TYPE vm300_backup_last_run_timestamp_seconds gauge'
        "vm300_backup_last_run_timestamp_seconds $now"
        '# HELP vm300_backup_last_success_timestamp_seconds When the nightly restic backup last succeeded.'
        '# TYPE vm300_backup_last_success_timestamp_seconds gauge'
        "vm300_backup_last_success_timestamp_seconds $last"
        '# HELP vm300_backup_success 1 if the last nightly restic backup succeeded.'
        '# TYPE vm300_backup_success gauge'
        "vm300_backup_success $ok"
    ) -join "`n"
    # The collector reads the file at any moment, so replace it whole.
    [IO.File]::WriteAllText("$prom.tmp", $text + "`n", (New-Object Text.UTF8Encoding $false))
    Move-Item "$prom.tmp" $prom -Force
}

$ok = 0
try {
    "$(Get-Date -Format s) start" | Add-Content $log
    # restic writes its warnings (a file it could not read) to stderr. Under
    # ErrorActionPreference Stop, PowerShell 5.1 turns the first stderr line of
    # a native command run with 2>&1 into a terminating error, which ended the
    # run before restic saved its snapshot. Continue for this call only, and
    # judge the run by restic's exit code.
    $ErrorActionPreference = 'Continue'
    $out = & "$dir\restic.exe" backup --use-fs-snapshot --no-scan --tag nightly `
        --repository-file "$dir\repository.txt" --password-file "$dir\password.txt" --cacert "$dir\rest-server.pem" `
        --files-from "$dir\include.txt" --exclude-file "$dir\exclude.txt" --exclude-caches 2>&1
    $rc = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $out | Select-Object -Last 15 | Add-Content $log
    # Exit 3: some files could not be read. The snapshot exists but is incomplete, so it counts as a failure.
    if ($rc -eq 0) { $ok = 1 } else { "$(Get-Date -Format s) restic exit $rc" | Add-Content $log }
}
catch { "$(Get-Date -Format s) $($_.Exception.Message)" | Add-Content $log }
finally {
    Write-Metrics $ok
    # Keep the log short: the last 500 lines.
    $lines = Get-Content $log -Tail 500; Set-Content $log $lines
}
if (-not $ok) { exit 1 }
