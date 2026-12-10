require ["fileinto", "imap4flags", "body", "regex"];

# Synology NAS_Barzini emails on every UPS transfer, including blips of a few
# seconds (2026-11-02, 2026-11-10). Viktor wants no alert for those
# (2026-11-10). Real outages are covered by Alertmanager's UPSOnBatteryEmail,
# which mails this mailbox after 1 minute on battery and every 10 minutes
# after. The NAS copies are kept, filed straight into Archive as read, for
# looking back at blips. Emil's copy of the same mail is not affected.
if allof (header :contains "from" "NAS_Barzini",
          header :contains "subject" "The UPS device connected to NAS_Barzini") {
    fileinto :flags "\\Seen" "Archive";
    stop;
}

# Renovate's Forgejo mail: renovate-bot's PRs, comments and dashboard issues on
# every repo, plus the "Renovate rails reverted" issue threads infra-agent
# opens. About 124 mails from 2026-11-26 to 2026-12-10. Viktor does not care
# when an upgrade lands (2026-12-10); the fixer agent works the reverts and
# Slack reports them. Filed into Archive as read. A mail that @-mentions
# viktor (the regex skips @viktorbarzin.me) still reaches the INBOX.
if allof (anyof (header :is "X-Forgejo-Sender" "renovate-bot",
                 header :contains "subject" "Renovate rails reverted"),
          not body :text :regex "@viktor([^a-zA-Z0-9_.-]|$)") {
    fileinto :flags "\\Seen" "Archive";
    stop;
}
