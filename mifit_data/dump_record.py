"""Download + decrypt the swim RECORD file, inspect header and raw bytes."""
from __future__ import annotations

from mifit.client import MiFit
from mifit.domains.workouts import sport_rows
from mifit.fds.ids import FileRef, RECORD, server_key
from mifit.fds.urls import request_urls
from mifit.fds.download import FdsDownloader
from mifit.fds.cipher import decrypt_body
from mifit.fds.binary import parse_header

START = 1793770369 - 3600
END = 1793773972 + 3600

client = MiFit()
t = client._transport
rows = sport_rows(t, START, END)

for row in rows.rows:
    if row.value is None:
        continue
    v = row.value
    if v.get("distance") != 1025:
        continue
    ref = FileRef(row.sid, v["time"], v["timezone"], v["proto_type"], RECORD)
    entries = request_urls(t, row.sid, [ref])
    e = entries[server_key(ref)]
    body = FdsDownloader().fetch(e.url)
    plain = decrypt_body(body, e.key_b64)
    open("swim_record.bin", "wb").write(plain)
    print("encrypted bytes:", len(body), "decrypted bytes:", len(plain))
    try:
        h = parse_header(plain, RECORD)
        print("header:", h.as_raw())
        print("mode:", h.mode, "validity len:", None if h.validity is None else len(h.validity))
    except Exception as exc:
        print("header parse error:", type(exc).__name__, exc)
    print("first 64 bytes hex:", plain[:64].hex())
