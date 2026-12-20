#!/usr/bin/env python3
"""Helper to pre-authenticate Bandwidth Sharing using email and password."""

import json
import os
import socket
import sys
import urllib.error
import urllib.request

API_BASE = "https://bandwidth-sharing.com/api"
USER_AGENT = "bandwidth-desktop/0.3.3"
DATA_DIR = os.path.join(os.environ.get("XDG_DATA_HOME", "/data"), "com.bandwidth-app.desktop")


def api_request(path, method="GET", token=None, payload=None):
    headers = {
        "User-Agent": USER_AGENT,
        "Accept": "application/json",
    }
    data = None
    if payload is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(payload).encode("utf-8")
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(f"{API_BASE}{path}", data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(body) if body else {}
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(body) if body else {}
        except Exception:
            parsed = {"raw": body}
        return e.code, parsed


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    session_file = os.path.join(DATA_DIR, "session")
    device_file = os.path.join(DATA_DIR, "device.json")
    gateways_file = os.path.join(DATA_DIR, "device.gateways.json")

    if os.path.isfile(device_file) and os.path.isfile(gateways_file):
        print("Bandwidth Sharing device configuration already exists.")
        return 0

    email = os.environ.get("BANDWIDTH_SHARING_EMAIL", "").strip()
    password = os.environ.get("BANDWIDTH_SHARING_PASSWORD", "")

    if not os.path.isfile(session_file):
        if not email or not password:
            print(
                "No Bandwidth Sharing session or device.json found, and "
                "BANDWIDTH_SHARING_EMAIL/BANDWIDTH_SHARING_PASSWORD are not set.",
                file=sys.stderr,
            )
            return 1

        print(f"Signing in to Bandwidth Sharing as {email}...")
        status, data = api_request(
            "/auth/login",
            method="POST",
            payload={"email": email, "password": password},
        )
        if status != 200 or not data.get("token"):
            err = data.get("error") or data
            print(f"Bandwidth Sharing login failed (HTTP {status}): {err}", file=sys.stderr)
            return 1

        with open(session_file, "w", encoding="utf-8") as f:
            f.write(data["token"])
        os.chmod(session_file, 0o600)
        print("Bandwidth Sharing session token saved.")

    with open(session_file, "r", encoding="utf-8") as f:
        token = f.read().strip()

    status, me = api_request("/me", token=token)
    if status == 200:
        print(f"Authenticated account: {me.get('email', email)} (terms_accepted={me.get('terms_accepted')})")
        if not me.get("terms_accepted"):
            print(
                "Warning: Terms of service have not been accepted yet for this account. "
                "Please sign in once on https://bandwidth-sharing.com or the desktop app to accept terms.",
                file=sys.stderr,
            )
    else:
        print(f"Warning: /me returned HTTP {status}: {me}", file=sys.stderr)

    if not os.path.isfile(device_file) or not os.path.isfile(gateways_file):
        device_name = (os.environ.get("DEVICE_NAME") or "").strip() or socket.gethostname()
        print(f"Enrolling Bandwidth Sharing device '{device_name}'...")
        status, setup = api_request(
            "/devices",
            method="POST",
            token=token,
            payload={
                "name": device_name,
                "platform": "linux",
                "app_version": "0.3.3",
            },
        )
        if status not in (200, 201) or not isinstance(setup.get("config"), dict):
            err = setup.get("error") or setup
            print(f"Bandwidth Sharing device enrollment failed (HTTP {status}): {err}", file=sys.stderr)
            return 1

        config = setup["config"]
        with open(device_file, "w", encoding="utf-8") as f:
            json.dump(config, f)
        os.chmod(device_file, 0o600)

        with open(gateways_file, "w", encoding="utf-8") as f:
            json.dump({"gateways": config.get("gateways", [])}, f)
        os.chmod(gateways_file, 0o600)
        print(f"Device '{device_name}' enrolled (id={config.get('device_id')}).")

    return 0


if __name__ == "__main__":
    sys.exit(main())
