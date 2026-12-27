#!/usr/bin/env python3
"""Make your own Secure Boot keys.

usage: secure_boot_keys.py DIR

Writes PK, KEK and db to DIR, each as NAME.key (secret), NAME.crt and NAME.auth.
The .auth files are what a firmware in setup mode accepts. Files that exist are
never replaced. Keep the .key files secret: whoever has db.key can sign a system
that your computer starts.
"""

import datetime
import pathlib
import struct
import subprocess
import sys
import uuid

GLOBAL = uuid.UUID("8be4df61-93ca-11d2-aa0d-00e098032b8c")
DATABASE = uuid.UUID("d719b2cb-3d3a-4596-a3bc-dad00e67656f")
X509 = uuid.UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072")
PKCS7 = uuid.UUID("4aafd29d-68df-49ee-8aa9-347d375665a7")
ATTRIBUTES = 0x27
DAYS = "7300"
KEYS = (("PK", GLOBAL, "PK"), ("KEK", GLOBAL, "PK"), ("db", DATABASE, "KEK"))


def run(*command, data=None):
    return subprocess.run(["openssl", *command], input=data, check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout


def der_content(data, at):
    first = data[at + 1]
    if first < 0x80:
        return at + 2, first
    count = first & 0x7F
    return at + 2 + count, int.from_bytes(data[at + 2:at + 2 + count], "big")


def without_wrapper(message):
    at, _ = der_content(message, 0)
    oid, length = der_content(message, at)
    inner, _ = der_content(message, oid + length)
    return message[inner:]


def signature_list(certificate, owner):
    entry = owner.bytes_le + certificate
    return X509.bytes_le + struct.pack("<III", 28 + len(entry), 0, len(entry)) + entry


def signed_variable(name, guid, content, folder, signer, now):
    stamp = struct.pack("<HBBBBBBIhBB", now.year, now.month, now.day, now.hour, now.minute,
                        now.second, 0, 0, 0, 0, 0)
    text = name.encode("utf-16-le") + guid.bytes_le + struct.pack("<I", ATTRIBUTES) + stamp + content
    message = run("cms", "-sign", "-binary", "-noattr", "-md", "sha256", "-outform", "DER",
                  "-signer", str(folder / f"{signer}.crt"), "-inkey", str(folder / f"{signer}.key"),
                  data=text)
    proof = without_wrapper(message)
    certificate = struct.pack("<IHH", 24 + len(proof), 0x0200, 0x0EF1) + PKCS7.bytes_le + proof
    return stamp + certificate + content


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    folder = pathlib.Path(sys.argv[1])
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if any((folder / f"{name}.key").exists() for name, _, _ in KEYS):
        print(f"{folder} already holds keys; nothing was changed", file=sys.stderr)
        return 1
    for name, _, _ in KEYS:
        run("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", DAYS, "-subj",
            f"/CN=ImplusOS {name}", "-keyout", str(folder / f"{name}.key"), "-out",
            str(folder / f"{name}.crt"))
        (folder / f"{name}.key").chmod(0o600)
    owner = uuid.uuid4()
    now = datetime.datetime.now(datetime.timezone.utc)
    for name, guid, signer in KEYS:
        certificate = run("x509", "-in", str(folder / f"{name}.crt"), "-outform", "DER")
        content = signature_list(certificate, owner)
        (folder / f"{name}.auth").write_bytes(signed_variable(name, guid, content, folder, signer, now))
    print(f"made PK, KEK and db in {folder}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
