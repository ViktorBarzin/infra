#!/usr/bin/env python3
"""Build, sign and deliver the "SMS to lab" iOS shortcut.

The shortcut posts the text it is given to ntfy topic "sms"; a Shortcuts
automation on Viktor's iPhone ("When I get a message", Run Immediately) runs it
for every incoming text. Design and setup: docs/architecture/sms-forward.md.

The phone token (Vault secret/sms-forward#phone_token, write-only on topic sms)
is baked into the file, so it is never published: the Mac serves it on the home
LAN for a few minutes at a random path, and the phone downloads it from there.
Rotating the token means re-running this and reinstalling.

Format lessons carried over from book-search tools/build_shortcut.py, learned
on a real phone: a variable embedded inside a text string arrives EMPTY, and in
a header dictionary only the FIRST item's variable resolves. So the token rides
in the static URL (ntfy reads ?auth=), the sender is the one header, and the
text is the whole request body.

Signing needs macOS (`shortcuts sign`), so this runs it on the Mac over ssh.
Find the Mac's address in the site router's DHCP leases; its DNS name can be
stale (2026-12-23: viktorbarzin-mac.viktorbarzin.lan named an old lease).

Run:  scripts/sms-forward-shortcut.py --mac viktorbarzin@<mac-lan-ip> [--minutes 20]
      scripts/sms-forward-shortcut.py --unsigned-only out.shortcut
"""

import argparse
import base64
import plistlib
import secrets
import subprocess
import sys
import uuid

# iOS names an imported shortcut after the FILE, so the file carries this name.
NAME = "SMS-to-lab"
NTFY = "https://ntfy.viktorbarzin.me/sms"
PLACEHOLDER = "\ufffc"
# What a new shortcut accepts by default in the Shortcuts app. The Messages
# automation hands over a message; listing the generic classes lets
# Run Shortcut pass it through without a conversion error.
INPUT_CLASSES = [
    "WFAppContentItem", "WFArticleContentItem", "WFContactContentItem",
    "WFDateContentItem", "WFEmailAddressContentItem", "WFGenericFileContentItem",
    "WFImageContentItem", "WFLocationContentItem", "WFPDFContentItem",
    "WFPhoneNumberContentItem", "WFRichTextContentItem", "WFStringContentItem",
    "WFURLContentItem",
]


def new_uuid() -> str:
    return str(uuid.uuid4()).upper()


def attachment(value: dict) -> dict:
    return {"Value": value, "WFSerializationType": "WFTextTokenAttachment"}


def shortcut_input(prop: str = "") -> dict:
    value = {"Type": "ExtensionInput", "Aggrandizements": []}
    if prop:
        value["Aggrandizements"] = [{"Type": "WFPropertyVariableAggrandizement", "PropertyName": prop}]
    return attachment(value)


def output_of(out_uuid: str, name: str) -> dict:
    return attachment({"OutputUUID": out_uuid, "OutputName": name, "Type": "ActionOutput"})


def text_token(parts: list) -> dict:
    string, attachments = "", {}
    for part in parts:
        if isinstance(part, str):
            string += part
        else:
            attachments[f"{{{len(string)}, 1}}"] = part["Value"]
            string += PLACEHOLDER
    return {"Value": {"string": string, "attachmentsByRange": attachments},
            "WFSerializationType": "WFTextTokenString"}


def action(identifier: str, **params) -> dict:
    return {"WFWorkflowActionIdentifier": identifier, "WFWorkflowActionParameters": params}


def build(token: str) -> dict:
    auth = base64.urlsafe_b64encode(f"Bearer {token}".encode()).decode().rstrip("=")
    text_uuid = new_uuid()
    actions = [
        # The message as plain text, so the body is the text itself rather
        # than however a message object serialises as a file.
        action("is.workflow.actions.detect.text", UUID=text_uuid, WFInput=shortcut_input()),
        action(
            "is.workflow.actions.downloadurl",
            UUID=new_uuid(),
            WFHTTPMethod="POST",
            WFURL=f"{NTFY}?auth={auth}",
            WFHTTPHeaders={
                "Value": {"WFDictionaryFieldValueItems": [{
                    "WFItemType": 0,
                    "WFKey": text_token(["X-Title"]),
                    "WFValue": shortcut_input("Sender"),
                }]},
                "WFSerializationType": "WFDictionaryFieldValue",
            },
            WFHTTPBodyType="File",
            WFRequestVariable=output_of(text_uuid, "Text"),
        ),
    ]
    return {
        "WFWorkflowClientVersion": "1200.3",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowName": NAME,
        "WFWorkflowTypes": [],
        "WFWorkflowInputContentItemClasses": INPUT_CLASSES,
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4282601983, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [],
        "WFWorkflowActions": actions,
    }


def ssh(mac: str, command: str, stdin: bytes = b"") -> bytes:
    return subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", mac, command],
                          input=stdin, capture_output=True, check=True).stdout


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mac", help="ssh target on the phone's LAN, such as viktorbarzin@192.168.1.207")
    ap.add_argument("--minutes", type=int, default=20, help="how long the Mac serves the file")
    ap.add_argument("--unsigned-only", metavar="OUT", help="write the unsigned file here and stop")
    args = ap.parse_args()

    token = subprocess.run(["vault", "kv", "get", "-field=phone_token", "secret/sms-forward"],
                           capture_output=True, text=True, check=True).stdout.strip()
    unsigned = plistlib.dumps(build(token), fmt=plistlib.FMT_BINARY)
    if args.unsigned_only:
        with open(args.unsigned_only, "wb") as fh:
            fh.write(unsigned)
        print(f"wrote {args.unsigned_only} (unsigned, {len(unsigned)} bytes)")
        return 0

    if not args.mac:
        ap.error("--mac is required unless --unsigned-only is given")
    host = args.mac.split("@")[-1]
    path = secrets.token_hex(8)
    work = "/tmp/sms-lab"
    # base64 over the ssh channel; macOS base64 wants -i/-o.
    # A rerun replaces the previous server, which still holds the port.
    ssh(args.mac, f"[ -f {work}.pid ] && kill $(cat {work}.pid) 2>/dev/null; "
        f"rm -rf {work} {work}.pid && mkdir -p {work}/{path} && cat > {work}/u.b64 && "
        f"/usr/bin/base64 -d -i {work}/u.b64 -o {work}/u.shortcut", base64.b64encode(unsigned))
    signed = f"{work}/{path}/{NAME}.shortcut"
    ssh(args.mac, f"shortcuts sign --mode anyone --input {work}/u.shortcut --output {signed} && "
        f"head -c 4 {signed} | grep -q AEA1 && rm -f {work}/u.b64 {work}/u.shortcut && "
        f"touch {work}/index.html && chmod -R a+rX {work}")
    # A plain index.html stops the server listing the random directory.
    ssh(args.mac, f"(nohup python3 -m http.server 8765 --bind {host} --directory {work} >/dev/null 2>&1 & "
        f"echo $! > {work}.pid; (sleep {args.minutes * 60}; kill $(cat {work}.pid); rm -rf {work} {work}.pid) "
        ">/dev/null 2>&1 &)")
    # The server starts in the background; print the link only once it answers.
    ssh(args.mac, f"for i in $(seq 20); do curl -fs -o /dev/null http://{host}:8765/ && exit 0; sleep 0.5; done; exit 1")
    print(f"open in Safari on the phone, same Wi-Fi, within {args.minutes} min:")
    print(f"  http://{host}:8765/{path}/{NAME}.shortcut")
    return 0


if __name__ == "__main__":
    sys.exit(main())
