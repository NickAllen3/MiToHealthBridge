"""Download every proto-9 swim RECORD in a range and dump header + head bytes.

Reverse-engineering aid only: format 9 v3 layout is unpublished; this keeps raw
samples side by side so summary/header fields can be checked against the known
workout figures. Writes raw bins under mifit_data/records/.
"""
from __future__ import annotations

import struct
from pathlib import Path

from mifit.client import MiFit, to_epoch_s
from mifit.domains.workouts import sport_rows
from mifit.fds.ids import FileRef, RECORD, server_key
from mifit.fds.urls import request_urls
from mifit.fds.download import FdsDownloader
from mifit.fds.cipher import decrypt_body

START = "2026-11-01"
END = "2026-11-30"
OUT = Path(__file__).resolve().parent / "records"


def main() -> None:
    client = MiFit()
    t = client._transport
    rows = sport_rows(t, to_epoch_s(START), to_epoch_s(END, end_of_day=True))
    dl = FdsDownloader()
    OUT.mkdir(exist_ok=True)
    for row in rows.rows:
        v = row.value
        if v is None or v.get("proto_type") != 9:
            continue
        dist = v.get("distance")
        ref = FileRef(row.sid, v["time"], v["timezone"], v["proto_type"], RECORD)
        entries = request_urls(t, row.sid, [ref])
        e = entries[server_key(ref)]
        plain = decrypt_body(dl.fetch(e.url), e.key_b64)
        ts, tz, ver, proto, mode = struct.unpack_from("<IbBBB", plain, 0)
        (OUT / f"swim_{dist}m.bin").write_bytes(plain)
        print(f"distance={dist}m dur={v.get('duration')}s len={len(plain)} "
              f"ver={ver} proto={proto} mode={mode} tz={tz}")
        print("  head:", plain[:48].hex(" "))


if __name__ == "__main__":
    main()
