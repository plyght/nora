"""Nora's private desktop relay: the iPhone publishes live/history, desktops read.

Dependency-free (standard library only). Listens on 127.0.0.1 and is exposed to
the tailnet with `tailscale serve --bg --https=8443 http://127.0.0.1:8732`.

Actions:
  init    create read/publish credentials in --data
  serve   run the relay; opens pairing for --pair minutes at start
  pair    open pairing on a running relay for --minutes and print a fresh code
  rotate  replace the read and/or publish token (--role); a running relay picks
          the new tokens up on its next request, old tokens stop working

Pairing: while pairing is open the relay holds a one-time code such as ABCD-EFGH.
It is printed to the terminal and kept in <data>/pairing.json (mode 0600) with a
nora-relay://pair?... QR payload, so a desktop app on the same machine can show
both. The iPhone needs the code to get a publish token. The relay proves that it
knows the code before the phone sends anything derived from it (see `pair_proof`),
so a look-alike relay on the LAN can't collect the phone's data. A code works
once. After MAX_PAIR_ATTEMPTS attempts, pairing closes and a new code is needed.
"""

import argparse
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock, RLock
from urllib.parse import quote, urlencode, urlsplit

MAX_HISTORY = 16 * 1024 * 1024
MAX_LIVE = 16 * 1024
LIVE_STATES = {"streaming", "waitingForSignal", "noSignal", "connecting", "idle", "failed"}
ROLES = ("read", "publish")
# Clock-skew allowance for a publisher's updatedAtMs. Ordering is clamped to the
# server's receive time (see `order_key`), so a future stamp cannot freeze data.
FUTURE_ALLOWANCE_S = 300
PAIR_FILE = "pairing.json"
RELAY_FILE = "relay.json"
# Unambiguous to read and type: no 0/O or 1/I/L.
CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
CODE_LENGTH = 8
# Pairing challenges allowed per code. Each phone attempt uses one, whether the
# code was right or wrong. A request after that closes pairing.
MAX_PAIR_ATTEMPTS = 5
CHALLENGE_SECONDS = 120
NONCE = re.compile(r"[0-9a-f]{32}")
PROOF = re.compile(r"[0-9a-f]{64}")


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


def new_code():
    return "".join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))


def display_code(code):
    return code[:4] + "-" + code[4:]


def fingerprint(publish_token):
    """Short identity of the relay's publishing credentials. The desktop and the
    iPhone both show it after pairing, so the user can check that they match."""
    return hashlib.sha256(b"nora-relay-fingerprint\n" + publish_token.encode("utf-8")).hexdigest()[:8]


def display_fingerprint(value):
    return value[:4].upper() + "-" + value[4:].upper()


def pair_proof(code, side, host, client_nonce, server_nonce):
    """HMAC-SHA256 keyed by the pairing code. The relay sends its proof ("relay")
    first. The phone checks it, and only then sends its own ("phone"). A relay
    that doesn't know the code therefore gets nothing to test guesses against."""
    message = "\n".join(("nora-pair-v1", side, host.lower(), client_nonce, server_nonce, "publish"))
    return hmac.new(code.encode("ascii"), message.encode("ascii"), hashlib.sha256).hexdigest()


def pair_uri(endpoint, ipv4, code):
    fields = {"endpoint": endpoint}
    if ipv4:
        fields["ipv4"] = ipv4
    fields["code"] = code
    return "nora-relay://pair?" + urlencode(fields, quote_via=quote, safe="")


def tailnet_ipv4(value):
    try:
        address = ipaddress.IPv4Address(value)
    except ValueError:
        return False
    return address in ipaddress.IPv4Network("100.64.0.0/10") and str(address) != "100.100.100.100"


def local_tailnet_ipv4():
    try:
        output = subprocess.run(["tailscale", "ip", "-4"], capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    return next((line.strip() for line in output.splitlines() if tailnet_ipv4(line.strip())), None)


def read_private_json(path):
    """A JSON object from a regular file only this user can read, or None."""
    try:
        stat = path.lstat()
        if not path.is_file() or stat.st_mode & 0o077 or stat.st_uid != os.geteuid():
            return None
        value = json.loads(path.read_text())
    except (OSError, ValueError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def open_pairing(root, minutes, endpoint, ipv4, publish_token):
    """Starts a pairing window with a fresh code, written to pairing.json."""
    code = new_code()
    state = {
        "code": code,
        "displayCode": display_code(code),
        "until": time.time() + minutes * 60,
        "endpoint": endpoint,
        "ipv4": ipv4,
        "fingerprint": fingerprint(publish_token),
        "uri": pair_uri(endpoint, ipv4, code) if endpoint else None,
        "paired": False,
    }
    save_json(root / PAIR_FILE, state)
    return state


def describe_pairing(state, minutes):
    lines = [f"Pair your iPhone: in Nora, open Desktop and enter code {state['displayCode']}",
             f"  The code works once, for the next {minutes:g} minutes."]
    if state.get("uri"):
        lines.append(f"  QR payload: {state['uri']}")
    lines.append(f"  Relay fingerprint: {display_fingerprint(state['fingerprint'])}")
    return "\n".join(lines)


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
        supplied = self.headers.get("Tailscale-User-Login", "").encode("utf-8")
        if not hmac.compare_digest(supplied, self.server.setup_owner) or not self.setup_caller_verified():
            return self.response(403, {"error": "forbidden"})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 512:
                return self.response(400)
            request = json.loads(self.rfile.read(size))
            role = request.get("role") if isinstance(request, dict) else None
        except (ValueError, OSError, RecursionError):
            return self.response(400)
        if role == "read":
            # Desktops find relays only among the owner's own tailnet nodes (from
            # `tailscale status`), so an open pairing window is enough for them.
            if self.server.pairing() is None:
                return self.response(403, {"error": "not-pairing"})
            return self.response(200, {"url": self.server.setup_endpoint, "readToken": self.credentials()["read"]})
        if role == "publish":
            return self.publish_setup(request)
        self.response(400)

    def publish_setup(self, request):
        """iPhone setup, in two requests while pairing is open:
          1. {"role":"publish","nonce":C}  ->  {"nonce":S,"proof":<relay proof>}
          2. {"role":"publish","nonce":C,"serverNonce":S,"proof":<phone proof>}
             ->  {"endpoint","token","fingerprint"}, and the code is used up.
        Each first step counts as an attempt."""
        client_nonce = request.get("nonce")
        if not isinstance(client_nonce, str) or not NONCE.fullmatch(client_nonce):
            return self.response(400, {"error": "code-required"})
        host = urlsplit(self.server.setup_endpoint).hostname
        with self.server.pairing_lock:
            state = self.server.pairing()
            if state is None or state["code"] is None:
                return self.response(403, {"error": "not-pairing"})
            code = state["code"]
            if "proof" not in request:
                if state["attempts"] >= MAX_PAIR_ATTEMPTS:
                    self.server.close_pairing()
                    return self.response(429, {"error": "locked"})
                state["attempts"] += 1
                server_nonce = secrets.token_hex(16)
                state["challenge"] = (client_nonce, server_nonce, time.time() + CHALLENGE_SECONDS)
                return self.response(200, {
                    "nonce": server_nonce,
                    "proof": pair_proof(code, "relay", host, client_nonce, server_nonce),
                })
            # Whatever the outcome, a challenge answers at most once.
            challenge, state["challenge"] = state["challenge"], None
            server_nonce, proof = request.get("serverNonce"), request.get("proof")
            if (challenge is None or time.time() > challenge[2]
                    or not isinstance(server_nonce, str) or not NONCE.fullmatch(server_nonce)
                    or not isinstance(proof, str) or not PROOF.fullmatch(proof)
                    or not hmac.compare_digest(challenge[0], client_nonce)
                    or not hmac.compare_digest(challenge[1], server_nonce)):
                return self.response(403, {"error": "mismatch"})
            expected = pair_proof(code, "phone", host, client_nonce, server_nonce)
            if not hmac.compare_digest(expected, proof):
                return self.response(403, {"error": "mismatch"})
            token = self.credentials()["publish"]
            self.server.finish_pairing(state, token)
        self.response(200, {"endpoint": self.server.setup_endpoint, "token": token, "fingerprint": fingerprint(token)})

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

    def pairing(self):
        """The open pairing window, or None. pairing.json is reloaded when it
        changes (`pair` writes a new one); attempt counts stay in memory, per code."""
        path = self.storage / PAIR_FILE
        with self.pairing_lock:
            try:
                stat = path.lstat()
                signature = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
            except OSError:
                signature = None
            if signature != self.pairing_signature:
                self.pairing_signature = signature
                self.pairing_state = None
                value = read_private_json(path) if signature else None
                if value is not None and type(value.get("until")) in (int, float):
                    code = value.get("code")
                    if code is None or (isinstance(code, str) and len(code) == CODE_LENGTH
                                        and all(character in CODE_ALPHABET for character in code)):
                        self.pairing_state = {"code": code, "until": float(value["until"]),
                                              "attempts": 0, "challenge": None, "record": value}
            state = self.pairing_state
            return state if state is not None and time.time() < state["until"] else None

    def close_pairing(self):
        with self.pairing_lock:
            self.pairing_state = None
            try:
                (self.storage / PAIR_FILE).unlink()
            except FileNotFoundError:
                pass
            except OSError:
                return
            self.pairing_signature = None

    def finish_pairing(self, state, publish_token):
        """The iPhone is paired, so the code is used up. The window stays open until
        it ends, so a desktop can still be set up, and pairing.json records that the
        phone paired for desktop apps to show."""
        with self.pairing_lock:
            state["code"] = None
            record = {key: value for key, value in state["record"].items() if key not in ("code", "displayCode", "uri")}
            record.update(paired=True, fingerprint=fingerprint(publish_token))
            state["record"] = record
            try:
                save_json(self.storage / PAIR_FILE, record)
                stat = (self.storage / PAIR_FILE).lstat()
                self.pairing_signature = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
            except OSError:
                pass


def build_server(args, credentials, address=None):
    server = Relay(address or ("127.0.0.1", args.port), Handler)
    server.storage = args.data
    server.credentials = credentials
    server.credentials_signature = None
    server.credentials_lock = Lock()
    server.pairing_lock = RLock()
    server.pairing_signature = False  # never matches, so the first check reads the file
    server.pairing_state = None
    server.setup_endpoint = args.endpoint
    server.setup_owner = (args.owner or "").encode("utf-8")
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
    return server


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="Nora's private desktop relay.",
        epilog="Pairing prints a one-time code (and a nora-relay://pair QR payload) that you enter or scan in "
               "Nora on the iPhone, under Desktop. Run `pair` to get a new code while the relay is running.")
    parser.add_argument("action", choices=("init", "serve", "pair", "rotate"))
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--port", type=int, default=8732)
    parser.add_argument("--endpoint", help="serve: this relay's https://<host>.ts.net:8443 address")
    parser.add_argument("--owner", help="serve: the Tailscale login allowed to pair")
    parser.add_argument("--ipv4", help="serve/pair: this host's Tailscale IPv4 for the QR payload "
                                       "(default: from `tailscale ip -4`)")
    parser.add_argument("--pair", type=float, default=10, metavar="MINUTES",
                        help="serve: open pairing for this many minutes after start (0 = not at start)")
    parser.add_argument("--minutes", type=float, default=10, help="pair: how long pairing stays open")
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
        args.endpoint = f"https://{endpoint.hostname}:8443"
    if args.ipv4 and not tailnet_ipv4(args.ipv4):
        parser.error("--ipv4 must be a Tailscale address (100.64.0.0/10)")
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
    try:
        credentials = load_credentials(args.data / "credentials.json")
    except (OSError, ValueError):
        parser.error("invalid relay credentials")
    if args.action == "pair":
        if not 0 < args.minutes <= 60:
            parser.error("--minutes must be between 0 and 60")
        relay = read_private_json(args.data / RELAY_FILE) or {}
        endpoint = args.endpoint or relay.get("endpoint")
        ipv4 = args.ipv4 or relay.get("ipv4")
        state = open_pairing(args.data, args.minutes, endpoint, ipv4 if tailnet_ipv4(str(ipv4)) else None,
                             credentials["publish"])
        print(describe_pairing(state, args.minutes), flush=True)
        return
    if not 0 <= args.pair <= 60:
        parser.error("--pair must be between 0 and 60 minutes")
    ipv4 = args.ipv4 or (local_tailnet_ipv4() if args.endpoint else None)
    if args.endpoint:
        # Lets `pair` (and desktop apps) build the QR payload without repeating it.
        save_json(args.data / RELAY_FILE, {"endpoint": args.endpoint, "ipv4": ipv4})
    with build_server(args, credentials) as server:
        if args.endpoint and args.pair > 0:
            state = open_pairing(args.data, args.pair, args.endpoint, ipv4, credentials["publish"])
            print(describe_pairing(state, args.pair), flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
