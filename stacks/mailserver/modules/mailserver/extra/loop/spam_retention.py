# Spam mailbox retention, the spam-retention task of the mailserver Loop
# (stacks/mailserver/modules/mailserver/main.tf, where the policy is). The Loop
# container mounts the mail volume at /var/mail and runs as vmail (5000), the
# owner of the Maildir files.
#
# Dovecot needs no resync after the unlinks: a Maildir may be changed by other
# programs, and Dovecot rescans cur/ when its mtime changes, so IMAP clients
# see the deletions on their next sync.
import os
import re
import sys
import time

SPAM = "/var/mail/viktorbarzin.me/spam/cur"
# Retention thresholds, in days, one per rule.
AUTOMATED_MAX_AGE_DAYS = 14
HUMAN_MAX_AGE_DAYS     = 90
HEADER_SCAN_BYTES      = 65536

AUTO_PATTERNS = (
    re.compile(rb"^list-unsubscribe:", re.IGNORECASE),
    re.compile(rb"^precedence:\s*(bulk|list|junk)", re.IGNORECASE),
    re.compile(rb"^auto-submitted:\s*auto-", re.IGNORECASE),
)

def is_automated(path):
    try:
        with open(path, "rb") as fh:
            head = fh.read(HEADER_SCAN_BYTES)
    except OSError:
        return False
    hdr, _, _ = head.partition(b"\r\n\r\n")
    if hdr == head:
        hdr, _, _ = head.partition(b"\n\n")
    for line in hdr.splitlines():
        for pat in AUTO_PATTERNS:
            if pat.search(line):
                return True
    return False

if not os.path.isdir(SPAM):
    print(f"SKIP: {SPAM} does not exist")
    sys.exit(0)

now = time.time()
scanned = auto_deleted = human_deleted = kept = errors = 0

for entry in sorted(os.listdir(SPAM)):
    path = os.path.join(SPAM, entry)
    try:
        st = os.stat(path)
    except OSError:
        errors += 1
        continue
    if not os.path.isfile(path):
        continue
    scanned += 1
    age_days = (now - st.st_mtime) / 86400
    automated = is_automated(path)

    if automated and age_days > AUTOMATED_MAX_AGE_DAYS:
        try:
            os.unlink(path)
            auto_deleted += 1
        except OSError:
            errors += 1
        continue
    if (not automated) and age_days > HUMAN_MAX_AGE_DAYS:
        try:
            os.unlink(path)
            human_deleted += 1
        except OSError:
            errors += 1
        continue
    kept += 1

# Counts for the log (Pushgateway format, not pushed).
print(f"spam_retention_scanned_total {scanned}")
print(f"spam_retention_auto_deleted_total {auto_deleted}")
print(f"spam_retention_human_deleted_total {human_deleted}")
print(f"spam_retention_kept_total {kept}")
print(f"spam_retention_errors_total {errors}")

print("Retention pass complete")
sys.exit(1 if errors else 0)
