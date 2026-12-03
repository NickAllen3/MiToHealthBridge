"""QR login with a retrying long-poll (mifit's built-in login gives up after one 120s read timeout).

Reuses mifit internals: request_qr_login / poll_qr_login / exchange_sts / save_session.
Writes the live QR image + URLs next to this script so the agent can show them.
"""
from __future__ import annotations

import sys
import time
import traceback
from pathlib import Path

import requests

from mifit.auth.qr import (
    exchange_sts,
    new_device_id,
    poll_qr_login,
    request_qr_login,
)
from mifit.auth.session import save_session
from mifit.errors import MiFitError, NotificationRequiredError
from mifit.region import SID

HERE = Path(__file__).resolve().parent
QR_IMG = HERE / "qr_live.png"
URLS = HERE / "qr_urls.txt"

POLL_TIMEOUT_S = 45.0          # single long-poll read timeout
RETRY_SLEEP_S = 2
MAX_CHALLENGE_ROUNDS = 4       # re-request a fresh QR this many times if it expires


def write_qr_files(login_url: str, qr_payload: str) -> None:
    URLS.write_text(f"login_url={login_url}\nqr_image={qr_payload}\n", encoding="utf-8")
    if qr_payload.startswith("http"):
        try:
            r = requests.get(qr_payload, timeout=15)
            r.raise_for_status()
            QR_IMG.write_bytes(r.content)
        except Exception as exc:  # noqa: BLE001
            print(f"[warn] could not download QR image: {exc}", flush=True)


def main() -> int:
    http = requests.Session()
    device_id = new_device_id()

    for round_no in range(1, MAX_CHALLENGE_ROUNDS + 1):
        print(f"[login] requesting QR challenge (round {round_no})...", flush=True)
        challenge = request_qr_login(http, SID, device_id=device_id)
        write_qr_files(challenge.login_url, challenge.qr_payload)
        print(f"[login] QR ready. Login URL: {challenge.login_url}", flush=True)
        print("[login] waiting for approval (retrying on read timeout)...", flush=True)

        deadline = time.time() + 60 * 9  # per-round wall clock
        while time.time() < deadline:
            try:
                result = poll_qr_login(challenge, http, timeout_s=POLL_TIMEOUT_S, device_id=device_id)
            except NotificationRequiredError as exc:
                print(f"[login] security confirmation required: {exc.notification_url}", flush=True)
                URLS.write_text(f"notification_url={exc.notification_url}\n", encoding="utf-8")
                return 2
            except requests.RequestException as exc:
                print(f"[login] poll read timeout/error ({type(exc).__name__}); retrying...", flush=True)
                time.sleep(RETRY_SLEEP_S)
                continue
            except MiFitError as exc:
                print(f"[login] business error, will refresh QR: {exc}", flush=True)
                break  # go request a fresh challenge
            else:
                session = exchange_sts(result, SID, http, device_id=device_id)
                path = save_session(session)
                print(f"[login] SUCCESS. Session saved to {path}", flush=True)
                return 0
        else:
            print("[login] round deadline reached; refreshing QR...", flush=True)

    print("[login] exhausted challenge rounds.", flush=True)
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        sys.exit(1)
