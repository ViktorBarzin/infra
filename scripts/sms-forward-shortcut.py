#!/usr/bin/env python3
"""Build, sign and deliver the "SMS to lab" iOS shortcut.

The shortcut posts the text it is given to ntfy topic "sms"; a Shortcuts
automation on Viktor's iPhone ("When I get a message", Run Immediately) runs it
for every incoming text. Design and setup: docs/architecture/sms-forward.md.

The phone token (Vault secret/sms-forward#phone_token, write-only on topic sms)
is baked into the file, so the signed file goes to the Mac's iCloud Drive and
nowhere public. Rotating the token means re-running this and reinstalling.

Format lessons carried over from book-search tools/build_shortcut.py, learned
on a real phone: a variable embedded inside a text string arrives EMPTY, and in
a header dictionary only the FIRST item's variable resolves. So the token rides
in the static URL (ntfy reads ?auth=), the sender is the one header, and the
text is the whole request body.

Signing needs macOS (`shortcuts sign`), so this runs it on the Mac over ssh.

Run:  scripts/sms-forward-shortcut.py [--mac viktorbarzin@mbp-london.viktorbarzin.lan] [--unsigned-only out.shortcut]
"""

import argparse
import base64
import plistlib
import subprocess
import sys
import uuid

NAME = "SMS to lab"
NTFY = "https://ntfy.viktorbarzin.me/sms"
ICLOUD = "~/Library/Mobile Documents/com~apple~CloudDocs"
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
    ap.add_argument("--mac", default="viktorbarzin@mbp-london.viktorbarzin.lan")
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

    # base64 over the ssh channel; macOS base64 wants -i/-o.
    ssh(args.mac, "cat > /tmp/sms-lab.b64 && /usr/bin/base64 -d -i /tmp/sms-lab.b64 -o /tmp/sms-lab-unsigned.shortcut",
        base64.b64encode(unsigned))
    dest = f'{ICLOUD}/{NAME}.shortcut'
    ssh(args.mac, "rm -f /tmp/sms-lab-signed.shortcut && "
        "shortcuts sign --mode anyone --input /tmp/sms-lab-unsigned.shortcut --output /tmp/sms-lab-signed.shortcut && "
        "head -c 4 /tmp/sms-lab-signed.shortcut | grep -q AEA1 && "
        f'cp /tmp/sms-lab-signed.shortcut "{dest.replace("~", "$HOME", 1)}" && '
        "rm -f /tmp/sms-lab.b64 /tmp/sms-lab-unsigned.shortcut /tmp/sms-lab-signed.shortcut")
    print(f"signed; saved to iCloud Drive as '{NAME}.shortcut' on {args.mac}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
