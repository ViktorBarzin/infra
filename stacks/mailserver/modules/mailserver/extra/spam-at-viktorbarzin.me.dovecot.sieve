require ["fileinto", "mailbox", "imap4flags"];

# The E2E round-trip probe (the mailserver Loop's email-roundtrip task)
# mails smoke-test@ every hour, and deletes the mail once it
# finds it. Since 2026-12-25 me@ sees this mailbox's INBOX as a shared folder,
# so every probe notified Viktor's devices before it was deleted. The probe is
# filed into E2E, a folder that is not shared with me@, and the probe reads
# that folder.
#
# A probe that rspamd flags as spam does not match, so the global
# spam_to_junk script files it into Junk and the probe reports a failure, as
# before.
if allof (address :is "to" "smoke-test@viktorbarzin.me",
          header :contains "subject" "[E2E Monitor] e2e-probe-",
          not header :contains "X-Spam-Flag" "YES",
          not header :contains "X-Spam" "Yes") {
    fileinto :create :flags "\\Seen" "E2E";
    stop;
}
