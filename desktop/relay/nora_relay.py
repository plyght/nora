"""Nora's private desktop relay: the iPhone publishes live/history, desktops read.

Dependency-free (standard library only). Listens on 127.0.0.1 and is exposed to
the tailnet with `tailscale serve --bg --https=8443 http://127.0.0.1:8732`.

Actions:
  init    create read/publish credentials in --data
  serve   run the relay
  pair    arm automatic setup (/v1/setup) on a running relay for --minutes
  rotate  replace the read and/or publish token (--role); a running relay picks
          the new tokens up on its next request, old tokens stop working
"""

import argparse
import hashlib
import hmac
import json
import os
import secrets
import socket
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock
from urllib.parse import urlsplit

MAX_HISTORY = 16 * 1024 * 1024
MAX_LIVE = 16 * 1024
LIVE_STATES = {"streaming", "waitingForSignal", "noSignal", "connecting", "idle", "failed"}
ROLES = ("read", "publish")
# Clock-skew allowance for a publisher's updatedAtMs. Ordering is clamped to the
# server's receive time (see `order_key`), so a future stamp cannot freeze data.
FUTURE_ALLOWANCE_S = 300
PAIR_FILE = "pair-until"


def now_ms():
    return int(time.time() * 1000)


def write_private(path, text):
    temporary = path.with_name(path.name + ".tmp")
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    temporary.replace(path)


def save_json(path, value):
    write_private(path, json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")))


def create_credentials(root):
    with (root / "credentials.json").open("x", encoding="utf-8") as file:
        json.dump({role: secrets.token_urlsafe(32) for role in ROLES}, file)


def rotate_credentials(root, role):
    path = root / "credentials.json"
    credentials = load_credentials(path)
    for name in ROLES if role == "all" else (role,):
        credentials[name] = secrets.token_urlsafe(32)
    save_json(path, credentials)
    return credentials


def load_credentials(path):
    credentials = json.loads(path.read_text())
    if (not isinstance(credentials, dict) or set(credentials) != set(ROLES)
            or any(not isinstance(token, str) or len(token) < 32 for token in credentials.values())):
        raise ValueError("invalid relay credentials")
    return credentials


def authorize(headers, secret):
    expected = ("Bearer " + secret).encode("ascii")
    return hmac.compare_digest(headers.get("Authorization", "").encode("utf-8"), expected)


def valid_timestamp(value):
    return type(value) is int and 0 < value < int((time.time() + FUTURE_ALLOWANCE_S) * 1000)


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


def order_key(updated_at_ms, received_ms):
    """Ordering position of an accepted update: its own stamp, but never later than
    when the server received it. A phone clock running ahead therefore cannot hold
    back the next real update."""
    return min(updated_at_ms, received_ms)


def is_stale(previous_key, updated_at_ms):
    return previous_key is not None and updated_at_ms < previous_key


def entity_tag(encoded):
    return '"' + hashlib.sha256(encoded).hexdigest()[:32] + '"'


def etag_matches(header, tag):
    if not header:
        return False
    if header.strip() == "*":
        return True
    return any(candidate.strip().removeprefix("W/") == tag for candidate in header.split(","))


def encode(data):
    return json.dumps(data, separators=(",", ":"), allow_nan=False).encode("utf-8")


def proc_address(host, port):
    """/proc/net/tcp spelling of an IPv4 endpoint (address in host byte order)."""
    packed = socket.inet_aton(host)
    return "".join("%02X" % byte for byte in reversed(packed)) + ":%04X" % port


def socket_owner_uid(peer, local, table="/proc/net/tcp"):
    """UID owning the *client* end of a loopback TCP connection, or None when it
    cannot be determined (no /proc, e.g. macOS)."""
    want_local, want_remote = proc_address(*peer), proc_address(*local)
    try:
        with open(table, encoding="ascii") as file:
            next(file, None)
            for line in file:
                fields = line.split()
                if len(fields) > 7 and fields[1] == want_local and fields[2] == want_remote:
                    return int(fields[7])
    except OSError:
        return None
    return None


def pair_armed(root, server_armed_until, now=None):
    now = time.time() if now is None else now
    if now < server_armed_until:
        return True
    path = root / PAIR_FILE
    try:
        stat = path.lstat()
        if not path.is_file() or stat.st_mode & 0o077 or stat.st_uid != os.geteuid():
            return False
        return now < float(path.read_text().strip())
    except (OSError, ValueError):
        return False


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def response(self, status, data=None, headers=None, encoded=None):
        if encoded is None:
            encoded = encode(data) if data is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(encoded) if status != 304 else 0))
        self.end_headers()
        if status != 304:
            self.wfile.write(encoded)

    def log_message(self, *_):
        pass

    def credentials(self):
        return self.server.current_credentials()

    def do_GET(self):
        if self.path == "/health":
            return self.response(200, {"ok": True})
        kind = self.server.routes.get(self.path)
        if kind is None:
            return self.response(404)
        if not authorize(self.headers, self.credentials()["read"]):
            return self.response(401)
        with self.server.data_lock:
            entry = self.server.latest.get(kind)
        if entry is None:
            return self.response(404)
        tag = {"ETag": entry["etag"]}
        if etag_matches(self.headers.get("If-None-Match"), entry["etag"]):
            return self.response(304, headers=tag)
        self.response(200, headers=tag, encoded=entry["encoded"])

    def setup_caller_verified(self):
        """The setup request must come from tailscaled (which sets the
        Tailscale-User-Login header for `tailscale serve`), not from any local
        process that can reach 127.0.0.1 and forge that header. The TCP peer is
        always loopback behind `tailscale serve`, so `tailscale whois` on it cannot
        identify the user; instead the client socket's owner must be tailscaled's
        UID. Where /proc is unavailable this check cannot run and only the pairing
        window protects setup."""
        uid = socket_owner_uid(self.client_address[:2], self.connection.getsockname()[:2])
        if uid is None:
            return not os.path.exists("/proc/net/tcp")
        return uid == self.server.tailscaled_uid

    def do_POST(self):
        if self.path != "/v1/setup" or not self.server.setup_endpoint:
            return self.response(404)
        if not pair_armed(self.server.storage, self.server.armed_until):
            return self.response(403)
        supplied = self.headers.get("Tailscale-User-Login", "").encode("utf-8")
        if not hmac.compare_digest(supplied, self.server.setup_owner) or not self.setup_caller_verified():
            return self.response(403)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 128:
                return self.response(400)
            request = json.loads(self.rfile.read(size))
            role = request.get("role") if isinstance(request, dict) else None
        except (ValueError, OSError, RecursionError):
            return self.response(400)
        credentials = self.credentials()
        if role == "read":
            return self.response(200, {"url": self.server.setup_endpoint, "readToken": credentials["read"]})
        if role == "publish":
            return self.response(200, {"endpoint": self.server.setup_endpoint, "token": credentials["publish"]})
        self.response(400)

    def do_PUT(self):
        kind = self.server.routes.get(self.path)
        if kind is None:
            return self.response(404)
        if not authorize(self.headers, self.credentials()["publish"]):
            return self.response(401)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= (MAX_LIVE if kind == "live" else MAX_HISTORY):
                return self.response(413)
            data = json.loads(self.rfile.read(size))
            if not valid_payload(kind, data):
                return self.response(400)
            received = now_ms()
            encoded = encode(data)
            with self.server.data_lock:
                previous = self.server.latest.get(kind)
                if is_stale(previous and previous["order"], data["updatedAtMs"]):
                    return self.response(409, {"error": "stale", "currentUpdatedAtMs": previous["data"]["updatedAtMs"]})
                if kind == "history":
                    write_private(self.server.storage / "history.json", encoded.decode("utf-8"))
                self.server.latest[kind] = {
                    "data": data,
                    "encoded": encoded,
                    "etag": entity_tag(encoded),
                    "order": order_key(data["updatedAtMs"], received),
                }
        except (ValueError, TypeError, UnicodeError, RecursionError):
            return self.response(400)
        except OSError:
            return self.response(503)
        self.response(204)


class Relay(ThreadingHTTPServer):
    def current_credentials(self):
        """Reload credentials.json when it changes, so `rotate` needs no restart."""
        path = self.storage / "credentials.json"
        with self.credentials_lock:
            try:
                stat = path.stat()
                signature = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
                if signature != self.credentials_signature:
                    self.credentials = load_credentials(path)
                    self.credentials_signature = signature
            except (OSError, ValueError):
                pass  # keep serving with the last valid tokens
            return self.credentials


def parse_args(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("init", "serve", "pair", "rotate"))
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--port", type=int, default=8732)
    parser.add_argument("--endpoint")
    parser.add_argument("--owner")
    parser.add_argument("--pair", type=float, default=10, metavar="MINUTES",
                        help="serve: accept automatic setup for this many minutes after start (0 = never)")
    parser.add_argument("--minutes", type=float, default=5, help="pair: how long setup stays armed")
    parser.add_argument("--role", choices=("read", "publish", "all"), default="all", help="rotate: which token")
    parser.add_argument("--tailscaled-uid", type=int, default=0,
                        help="UID tailscaled runs as; only its connections may use setup (Linux)")
    return parser, parser.parse_args(argv)


def main(argv=None):
    parser, args = parse_args(argv)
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
    if args.action == "rotate":
        try:
            rotate_credentials(args.data, args.role)
        except (OSError, ValueError) as error:
            parser.error(str(error))
        print(f"rotated {args.role} token(s); re-run setup on the devices that use them", file=sys.stderr)
        return
    if args.action == "pair":
        if not 0 < args.minutes <= 60:
            parser.error("--minutes must be between 0 and 60")
        write_private(args.data / PAIR_FILE, str(time.time() + args.minutes * 60))
        print(f"setup armed for {args.minutes:g} minutes", file=sys.stderr)
        return
    if not 0 <= args.pair <= 60:
        parser.error("--pair must be between 0 and 60 minutes")
    try:
        credentials = load_credentials(args.data / "credentials.json")
    except (OSError, ValueError):
        parser.error("invalid relay credentials")
    with Relay(("127.0.0.1", args.port), Handler) as server:
        server.storage = args.data
        server.credentials = credentials
        server.credentials_signature = None
        server.credentials_lock = Lock()
        server.setup_endpoint = args.endpoint
        server.setup_owner = (args.owner or "").encode("utf-8")
        server.armed_until = time.time() + args.pair * 60
        server.tailscaled_uid = args.tailscaled_uid
        server.latest = {}
        server.data_lock = Lock()
        server.routes = {"/v1/live": "live", "/v1/history": "history"}
        try:
            history = json.loads((args.data / "history.json").read_text())
            if valid_payload("history", history):
                encoded = encode(history)
                server.latest["history"] = {
                    "data": history,
                    "encoded": encoded,
                    "etag": entity_tag(encoded),
                    "order": order_key(history["updatedAtMs"], now_ms()),
                }
        except (FileNotFoundError, ValueError, RecursionError):
            pass
        server.serve_forever()


if __name__ == "__main__":
    main()
