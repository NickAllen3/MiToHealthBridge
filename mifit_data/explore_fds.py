"""Probe whether the swim (proto 9) has a stored FDS record/GPS file in the cloud."""
from __future__ import annotations

from mifit.client import MiFit
from mifit.domains.workouts import sport_rows
from mifit.fds.ids import FileRef, RECORD, GPS, server_key
from mifit.fds.urls import request_urls

START = 1793770369 - 3600
END = 1793773972 + 3600

client = MiFit()
t = client._transport
rows = sport_rows(t, START, END)

for i, row in enumerate(rows.rows):
    if row.value is None:
        print(f"row {i}: note={row.note}")
        continue
    v = row.value
    print(f"row {i}: time={v.get('time')} proto={v.get('proto_type')} sid={'yes' if row.sid else 'NO'} "
          f"distance={v.get('distance')} version={v.get('version')} tz={v.get('timezone')}")
    if v.get("distance") == 1025:
        refs = [
            FileRef(row.sid, v["time"], v["timezone"], v["proto_type"], RECORD),
            FileRef(row.sid, v["time"], v["timezone"], v["proto_type"], GPS),
        ]
        entries = request_urls(t, row.sid, refs)
        for ref in refs:
            e = entries.get(server_key(ref))
            kind = "RECORD" if ref.file_type == RECORD else "GPS"
            if e is None:
                print(f"   [{kind}] no entry in map")
            else:
                print(f"   [{kind}] url={'yes' if e.url else 'no'} key_b64={'yes' if e.key_b64 else 'no'} method={e.method}")
