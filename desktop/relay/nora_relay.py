import argparse
import hmac
import json
import os
import secrets
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock
from urllib.parse import urlsplit
import time

MAX_HISTORY = 16 * 1024 * 1024
MAX_LIVE = 16 * 1024
LIVE_STATES = {"streaming", "waitingForSignal", "noSignal", "connecting", "idle", "failed"}


def save_json(path, value):
    temporary = path.with_suffix(".tmp")
    with temporary.open("w", encoding="utf-8") as file:
        json.dump(value, file, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
    temporary.replace(path)


def create_credentials(root):
    with (root / "credentials.json").open("x", encoding="utf-8") as file:
        json.dump({role: secrets.token_urlsafe(32) for role in ("read", "publish")}, file)


def authorize(headers, secret):
    expected = ("Bearer " + secret).encode("ascii")
    return hmac.compare_digest(headers.get("Authorization", "").encode("utf-8"), expected)


def valid_timestamp(value):
    return type(value) is int and 0 < value < int((time.time() + 300) * 1000)


def valid_payload(kind, data):
    if not isinstance(data, dict) or not valid_timestamp(data.get("updatedAtMs")):
        return False
    if kind == "history":
        return (set(data) == {"updatedAtMs", "summary", "hourlyHR"}
                and isinstance(data["summary"], dict) and isinstance(data["hourlyHR"], dict))
    if set(data) != {"updatedAtMs", "bpm", "hrv", "stress", "state"} or data["state"] not in LIVE_STATES:
        return False
    return all(
        data[field] is None or (type(data[field]) in (float, int) and low <= data[field] <= high)
        for field, low, high in (("bpm", 20, 240), ("hrv", 0, 2_000), ("stress", 0, 100))
    )


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def response(self, status, data=None):
        encoded = json.dumps(data, separators=(",", ":"), allow_nan=False).encode("utf-8") if data is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == "/health":
            return self.response(200, {"ok": True})
        kind = self.server.routes.get(self.path)
        if kind is None:
            return self.response(404)
        if not authorize(self.headers, self.server.credentials["read"]):
            return self.response(401)
        with self.server.data_lock:
            data = self.server.latest.get(kind)
        self.response(200, data) if data is not None else self.response(404)

    def do_POST(self):
        if self.path != "/v1/setup" or not self.server.setup_endpoint:
            return self.response(404)
        supplied = self.headers.get("Tailscale-User-Login", "").encode("utf-8")
        if not hmac.compare_digest(supplied, self.server.setup_owner):
            return self.response(403)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 128:
                return self.response(400)
            request = json.loads(self.rfile.read(size))
            role = request.get("role") if isinstance(request, dict) else None
        except (ValueError, OSError):
            return self.response(400)
        if role == "read":
            return self.response(200, {"url": self.server.setup_endpoint, "readToken": self.server.credentials["read"]})
        if role == "publish":
            return self.response(200, {"endpoint": self.server.setup_endpoint, "token": self.server.credentials["publish"]})
        self.response(400)

    def do_PUT(self):
        kind = self.server.routes.get(self.path)
        if kind is None:
            return self.response(404)
        if not authorize(self.headers, self.server.credentials["publish"]):
            return self.response(401)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= (MAX_LIVE if kind == "live" else MAX_HISTORY):
                return self.response(413)
            data = json.loads(self.rfile.read(size))
            if not valid_payload(kind, data):
                return self.response(400)
            with self.server.data_lock:
                previous = self.server.latest.get(kind)
                if previous is None or previous["updatedAtMs"] <= data["updatedAtMs"]:
                    if kind == "history":
                        save_json(self.server.storage / "history.json", data)
                    self.server.latest[kind] = data
        except (ValueError, TypeError, UnicodeError):
            return self.response(400)
        except OSError:
            return self.response(503)
        self.response(204)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("init", "serve"))
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--port", type=int, default=8732)
    parser.add_argument("--endpoint")
    parser.add_argument("--owner")
    args = parser.parse_args()
    if args.owner or args.endpoint:
        if not args.owner or not args.endpoint:
            parser.error("setup requires both --endpoint and --owner")
        endpoint = urlsplit(args.endpoint)
        if (endpoint.scheme != "https" or not endpoint.hostname or not endpoint.hostname.endswith(".ts.net")
                or endpoint.port != 8443 or endpoint.path not in ("", "/")
                or endpoint.username or endpoint.password or endpoint.query or endpoint.fragment):
            parser.error("setup endpoint must be a Tailscale HTTPS address on port 8443")
    os.umask(0o077)
    args.data.mkdir(parents=True, exist_ok=True)
    if args.data.stat().st_mode & 0o077:
        parser.error("the relay data directory must be private (mode 0700)")
    if args.action == "init":
        create_credentials(args.data)
        return
    credentials = json.loads((args.data / "credentials.json").read_text())
    if set(credentials) != {"read", "publish"} or any(len(token) < 32 for token in credentials.values()):
        parser.error("invalid relay credentials")
    with ThreadingHTTPServer(("127.0.0.1", args.port), Handler) as server:
        server.storage = args.data
        server.credentials = credentials
        server.setup_endpoint = args.endpoint
        server.setup_owner = (args.owner or "").encode("utf-8")
        server.latest = {}
        server.data_lock = Lock()
        server.routes = {"/v1/live": "live", "/v1/history": "history"}
        try:
            history = json.loads((args.data / "history.json").read_text())
            if valid_payload("history", history):
                server.latest["history"] = history
        except (FileNotFoundError, ValueError):
            pass
        server.serve_forever()


if __name__ == "__main__":
    main()
