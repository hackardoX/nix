"""Push Finpension portfolio values into Sure as valuations.

Usage: finpension-sync [DAYS]   (DAYS = 0 pushes the whole history, default 7)
"""

import base64
import hashlib
import hmac
import json
import os
import struct
import sys
import time
import urllib.error
import urllib.request
from datetime import date, timedelta

AUTH = "https://accounts.finpension.ch/api"
# Coarse to fine: finer ranges (daily) override coarser ones (weekly) per date.
RANGES = ("MAX", "1Y", "3M", "1M")

with open(os.environ["FINPENSION_SYNC_CONFIG"]) as config_file:
    cfg = json.load(config_file)
finpension_headers = {
    "Origin": "https://app.finpension.ch",
    "User-Agent": "Mozilla/5.0 (compatible; sure-finance-sync)",
    "x-app-platform": "web",
    "x-app-version": cfg["appVersion"],
}


def secret(env):
    with open(os.environ[env]) as secret_file:
        return secret_file.read().strip()


def call(method, url, body=None, headers=None):
    data = None if body is None else json.dumps(body).encode()
    all_headers = {"Accept": "application/json", **(headers or {})}
    if data is not None:
        all_headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data, all_headers, method=method)
    while True:
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                raw = response.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as error:
            if error.code != 429:
                # The response body is not printed: it may echo credentials.
                raise SystemExit(f"{method} {url} failed with {error.code}")
            wait = min(int(error.headers.get("Retry-After", 3600)), 3600) + 1
            print(f"rate limited, waiting {wait}s", flush=True)
            time.sleep(wait)


def totp(key):
    key = key.replace(" ", "").upper()
    key = base64.b32decode(key + "=" * (-len(key) % 8))
    digest = hmac.new(
        key, struct.pack(">Q", int(time.time()) // 30), hashlib.sha1
    ).digest()
    offset = digest[-1] & 15
    code = struct.unpack(">I", digest[offset:offset + 4])[0] & 0x7FFFFFFF
    return f"{code % 10**6:06d}"


def login():
    credentials = {
        "country_code": cfg["countryCode"],
        "mobile_number": secret("FINPENSION_MOBILE_FILE"),
        "password": secret("FINPENSION_PASSWORD_FILE"),
    }
    first = call("POST", f"{AUTH}/login", credentials, finpension_headers)
    method = (first or {}).get("method")
    print(f"2fa method: {method}", flush=True)
    if method == "sms":
        raise SystemExit("account uses SMS 2FA, enable the authenticator app")
    code = totp(secret("FINPENSION_TOTP_SECRET_FILE"))
    second = call(
        "POST", f"{AUTH}/login2fa", {**credentials, "code": code}, finpension_headers
    )
    return second["token"]


days = int(sys.argv[1]) if len(sys.argv) > 1 else 7
cutoff = (date.today() - timedelta(days=days)).isoformat() if days else ""
sure_headers = {"X-Api-Key": secret("SURE_API_KEY_FILE")}
token = login()
bearer = {**finpension_headers, "Authorization": f"Bearer {token}"}

try:
    for product, settings in cfg["products"].items():
        for portfolio, account in settings["accounts"].items():
            url = (
                f"https://{settings['host']}/api/portfolios/performance?id={portfolio}"
            )
            history = call("GET", url, None, bearer)["history"]["value"]
            points = {}
            for name in RANGES:
                for point in history.get(name, []):
                    points[point["date"]] = point["value"]
            if not points:
                raise SystemExit(f"{product} {portfolio}: no history in {RANGES}")
            pushed = 0
            for day, value in sorted(points.items()):
                if day < cutoff:
                    continue
                valuation = {"account_id": account, "amount": value, "date": day}
                call(
                    "POST",
                    f"{cfg['sureUrl']}/api/v1/valuations",
                    {"valuation": valuation},
                    sure_headers,
                )
                pushed += 1
            print(f"{product} {portfolio}: {pushed} valuations", flush=True)
finally:
    try:
        call("POST", f"{AUTH}/logout", {}, bearer)
    except SystemExit:
        pass
