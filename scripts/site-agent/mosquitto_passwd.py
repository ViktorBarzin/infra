#!/usr/bin/env python3
"""Write a Mosquitto 2.0 password file without mosquitto_passwd.

The routers run mosquitto-nossl, which ships no mosquitto_passwd, so the
provision scripts build the file on the provisioning host. Each line is
`user:$7$<iterations>$<salt>$<hash>`: PBKDF2-HMAC-SHA512 with a 12-byte salt
and a 64-byte hash, both standard base64, as Mosquitto 2.0 writes it.

    mosquitto_passwd.py CURRENT_FILE < users

stdin holds one `user<TAB>password` line per user; the password never goes on
a command line. CURRENT_FILE is the router's present file (empty or missing on
a first run). A user whose line there still matches its password keeps that
line, so a second run writes the same bytes and the provision run reports no
change. The new file goes to stdout.
"""

import base64
import hashlib
import hmac
import os
import sys

ITERATIONS = 101
SALT_BYTES = 12


def digest(password: str, salt: bytes, iterations: int) -> bytes:
    return hashlib.pbkdf2_hmac("sha512", password.encode(), salt, iterations, 64)


def make_line(user: str, password: str) -> str:
    salt = os.urandom(SALT_BYTES)
    h = digest(password, salt, ITERATIONS)
    return "%s:$7$%d$%s$%s" % (
        user,
        ITERATIONS,
        base64.b64encode(salt).decode(),
        base64.b64encode(h).decode(),
    )


def matches(line: str, password: str) -> bool:
    try:
        _, rest = line.split(":", 1)
        empty, kind, iterations, salt, h = rest.split("$")
        if empty or kind != "7":
            return False
        want = digest(password, base64.b64decode(salt), int(iterations))
        return hmac.compare_digest(want, base64.b64decode(h))
    except ValueError:
        return False


def main() -> int:
    current = {}
    if len(sys.argv) > 1 and os.path.exists(sys.argv[1]):
        with open(sys.argv[1]) as f:
            for line in f.read().splitlines():
                if ":" in line:
                    current[line.split(":", 1)[0]] = line
    out = []
    for raw in sys.stdin.read().splitlines():
        if not raw.strip():
            continue
        user, password = raw.split("\t", 1)
        if not password:
            print("mosquitto_passwd: empty password for %s" % user, file=sys.stderr)
            return 1
        old = current.get(user)
        out.append(old if old and matches(old, password) else make_line(user, password))
    sys.stdout.write("".join(line + "\n" for line in out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
