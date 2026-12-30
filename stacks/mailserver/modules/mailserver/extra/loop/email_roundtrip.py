# E2E mail round trip, the email-roundtrip task of the mailserver Loop
# (stacks/mailserver/modules/mailserver/main.tf): send a probe through Brevo
# to smoke-test@ (catch-all -> spam@), find it over IMAP, push the result to
# the Pushgateway (EmailRoundtrip* alerts) and Uptime Kuma.
import requests, imaplib, time, uuid, sys, ssl

# The mailserver-probe-secrets Secret is mounted as files, read at each run,
# so a rotated key is picked up without restarting the mailserver pod.
def secret(name):
    with open(f"/secrets/probe/{name}") as fh:
        return fh.read().strip()

BREVO_API_KEY = secret("BREVO_API_KEY")
IMAP_USER = "spam@viktorbarzin.me"
IMAP_PASS = secret("EMAIL_MONITOR_IMAP_PASSWORD")
IMAP_HOST = "mailserver.mailserver.svc.cluster.local"
PUSHGATEWAY = "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/email-roundtrip-monitor"
DOMAIN = "viktorbarzin.me"

marker = f"e2e-probe-{uuid.uuid4().hex[:12]}"
subject = f"[E2E Monitor] {marker}"
recipient = f"smoke-test@{DOMAIN}"
start = time.time()
success = 0
duration = 0

try:
    # Step 0: Defensive unblock. Brevo permanently blocks a recipient after a
    # single hardBounce — once blocked, every subsequent /smtp/email request
    # returns 201 but the message is silently dropped (event=blocked).
    # Single transient pod outage → permanent probe outage. Idempotent: 204 if
    # the recipient was blocked, 404 if not blocked — both are fine.
    try:
        unblock = requests.delete(
            f"https://api.brevo.com/v3/smtp/blockedContacts/{recipient}",
            headers={"api-key": BREVO_API_KEY, "Accept": "application/json"},
            timeout=10,
        )
        if unblock.status_code == 204:
            print(f"WARN: {recipient} was blocked at Brevo, unblocked")
    except Exception as ue:
        print(f"Unblock attempt failed (non-critical): {ue}")

    # Step 1: Send via Brevo Transactional Email API to smoke-test@ (hits catch-all -> spam@)
    resp = requests.post(
        "https://api.brevo.com/v3/smtp/email",
        headers={
            "api-key": BREVO_API_KEY,
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        json={
            "sender": {"name": "Monitoring", "email": f"monitoring@{DOMAIN}"},
            "to": [{"email": recipient}],
            "subject": subject,
            "textContent": f"E2E email monitoring probe {marker}. Auto-generated, will be deleted.",
        },
        timeout=30,
    )
    resp.raise_for_status()
    print(f"Sent test email via Brevo: {resp.status_code} marker={marker}")

    # Step 2: Wait for delivery, retry IMAP up to 5 min (15 x 20s)
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    found = False
    for attempt in range(15):
        time.sleep(20)
        try:
            imap = imaplib.IMAP4_SSL(IMAP_HOST, 993, ssl_context=ctx, timeout=10)
            imap.login(IMAP_USER, IMAP_PASS)
            # spam@ sieve files probes into E2E, not the INBOX shared with me@.
            # Before the first probe after the sieve lands the folder does
            # not exist yet; select then fails and this attempt retries.
            imap.select("E2E")
            _, msg_ids = imap.search(None, "SUBJECT", marker)
            if msg_ids[0]:
                found = True
                print(f"Found test email after {attempt+1} attempts")
            # Delete ALL e2e probe emails (current + any leftovers from previous runs)
            if found:
                try:
                    _, all_e2e = imap.search(None, "SUBJECT", "e2e-probe")
                    if all_e2e[0]:
                        e2e_ids = all_e2e[0].split()
                        for mid in e2e_ids:
                            imap.store(mid, "+FLAGS", "(\\Deleted)")
                        imap.expunge()
                        print(f"Deleted {len(e2e_ids)} e2e probe email(s)")
                except Exception as de:
                    print(f"Delete failed (non-critical): {de}")
            imap.logout()
            if found:
                break
        except Exception as e:
            print(f"IMAP attempt {attempt+1} failed: {e}")

    duration = time.time() - start
    if found:
        success = 1
        print(f"Round-trip SUCCESS in {duration:.1f}s")
    else:
        print(f"Round-trip FAILED - email not found after {duration:.1f}s")

except Exception as e:
    duration = time.time() - start
    print(f"ERROR: {e}")

# Push metrics to Pushgateway. On failure we omit email_roundtrip_last_success_timestamp
# and POST (not PUT) so the prior successful timestamp is preserved — otherwise pushing 0
# makes EmailRoundtripStale fire immediately alongside EmailRoundtripFailing.
metric_lines = [
    "# HELP email_roundtrip_success Whether the last e2e email probe succeeded",
    "# TYPE email_roundtrip_success gauge",
    f"email_roundtrip_success {success}",
    "# HELP email_roundtrip_duration_seconds Duration of the last e2e email probe",
    "# TYPE email_roundtrip_duration_seconds gauge",
    f"email_roundtrip_duration_seconds {duration:.2f}",
]
if success:
    metric_lines += [
        "# HELP email_roundtrip_last_success_timestamp Unix timestamp of last successful probe",
        "# TYPE email_roundtrip_last_success_timestamp gauge",
        f"email_roundtrip_last_success_timestamp {int(time.time())}",
    ]
metrics = "\n".join(metric_lines) + "\n"
UPTIME_KUMA_URL = "http://uptime-kuma.uptime-kuma.svc.cluster.local/api/push/hLtyRKgeZO?status=up&msg=OK&ping=" + str(int(duration))

def push_with_retry(label, func, url):
    # 3 attempts with exponential backoff (1s, 2s, 4s). Returns True on success, False otherwise.
    # Final failure logs ERROR with URL + status code (or exception) so the pod log surfaces the drop.
    last_status = None
    last_exc = None
    for attempt in range(3):
        try:
            resp = func()
            last_status = resp.status_code
            if 200 <= resp.status_code < 300:
                print(f"Pushed to {label} (attempt {attempt+1}, status {resp.status_code})")
                return True
            last_exc = None
        except Exception as e:
            last_exc = e
            last_status = None
        if attempt < 2:
            time.sleep(2 ** attempt)
    detail = f"status={last_status}" if last_exc is None else f"exception={last_exc!r}"
    print(f"ERROR: Failed to push to {label} after 3 attempts: url={url} {detail}", file=sys.stderr)
    return False

pushgateway_ok = push_with_retry(
    "Pushgateway",
    lambda: requests.post(PUSHGATEWAY, data=metrics, timeout=10),
    PUSHGATEWAY,
)

# Push to Uptime Kuma on success
uptime_kuma_ok = True
if success:
    uptime_kuma_ok = push_with_retry(
        "Uptime Kuma",
        lambda: requests.get(UPTIME_KUMA_URL, timeout=10),
        UPTIME_KUMA_URL,
    )

# Exit non-zero when the round-trip itself failed, OR when BOTH push endpoints
# failed after all retries (only possible on the success path — on failure we
# only attempt Pushgateway, and the round-trip failure already dominates exit).
both_pushes_failed = success and (not pushgateway_ok) and (not uptime_kuma_ok)
sys.exit(0 if (success and not both_pushes_failed) else 1)
