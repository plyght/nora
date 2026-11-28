"""Tests for the relay's pairing-code setup. Standard library only:
python3 -m unittest desktop/relay/test_nora_relay.py"""

import http.client
import json
import os
import secrets
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import nora_relay as relay  # noqa: E402

ENDPOINT = "https://nora.tailnet-1234.ts.net:8443"
HOST = "nora.tailnet-1234.ts.net"
OWNER = "owner@example.com"


class PairingTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        os.chmod(self.root, 0o700)
        relay.create_credentials(self.root)
        self.credentials = relay.load_credentials(self.root / "credentials.json")
        args = SimpleNamespace(data=self.root, port=0, endpoint=ENDPOINT, owner=OWNER,
                               tailscaled_uid=os.geteuid())
        self.server = relay.build_server(args, self.credentials, ("127.0.0.1", 0))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.directory.cleanup()

    def open_pairing(self, minutes=5):
        return relay.open_pairing(self.root, minutes, ENDPOINT, "100.101.102.103", self.credentials["publish"])

    def post(self, body, owner=OWNER):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=5)
        encoded = json.dumps(body).encode()
        headers = {"Content-Type": "application/json", "Content-Length": str(len(encoded))}
        if owner:
            headers["Tailscale-User-Login"] = owner
        connection.request("POST", "/v1/setup", body=encoded, headers=headers)
        response = connection.getresponse()
        data = response.read()
        connection.close()
        return response.status, json.loads(data) if data else None

    def pair(self, code):
        """What the iPhone does: challenge, check the relay's proof, answer.
        Returns (step, status, body); step 1 stops when the relay's proof fails."""
        nonce = secrets.token_hex(16)
        status, body = self.post({"role": "publish", "nonce": nonce})
        if status != 200:
            return 1, status, body
        expected = relay.pair_proof(code, "relay", HOST, nonce, body["nonce"])
        if body["proof"] != expected:
            return 1, "relay-proof-mismatch", body
        proof = relay.pair_proof(code, "phone", HOST, nonce, body["nonce"])
        status, body = self.post({"role": "publish", "nonce": nonce, "serverNonce": body["nonce"], "proof": proof})
        return 2, status, body

    def test_code_format_and_qr_payload(self):
        state = self.open_pairing()
        self.assertEqual(len(state["code"]), relay.CODE_LENGTH)
        self.assertTrue(set(state["code"]) <= set(relay.CODE_ALPHABET))
        self.assertEqual(state["displayCode"], state["code"][:4] + "-" + state["code"][4:])
        self.assertEqual((self.root / relay.PAIR_FILE).stat().st_mode & 0o777, 0o600)
        uri = urlsplit(state["uri"])
        self.assertEqual((uri.scheme, uri.netloc, uri.path), ("nora-relay", "pair", ""))
        fields = parse_qs(uri.query)
        self.assertEqual(fields, {"endpoint": [ENDPOINT], "ipv4": ["100.101.102.103"], "code": [state["code"]]})

    def test_publish_setup_requires_open_pairing_and_a_code(self):
        self.assertEqual(self.pair("ABCDEFGH")[1], 403)
        self.open_pairing()
        status, body = self.post({"role": "publish"})
        self.assertEqual((status, body), (400, {"error": "code-required"}))

    def test_correct_code_pairs_and_returns_token_with_fingerprint(self):
        state = self.open_pairing()
        step, status, body = self.pair(state["code"])
        self.assertEqual((step, status), (2, 200))
        self.assertEqual(body["endpoint"], ENDPOINT)
        self.assertEqual(body["token"], self.credentials["publish"])
        self.assertEqual(body["fingerprint"], relay.fingerprint(self.credentials["publish"]))
        self.assertEqual(len(body["fingerprint"]), 8)
        record = json.loads((self.root / relay.PAIR_FILE).read_text())
        self.assertTrue(record["paired"])
        self.assertNotIn("code", record)
        self.assertNotIn("uri", record)

    def test_wrong_code_is_caught_by_the_phone_before_it_sends_a_proof(self):
        state = self.open_pairing()
        wrong = "".join("A" if character != "A" else "B" for character in state["code"])
        self.assertEqual(self.pair(wrong)[:2], (1, "relay-proof-mismatch"))

    def test_wrong_proof_is_rejected_and_spends_the_challenge(self):
        state = self.open_pairing()
        nonce = secrets.token_hex(16)
        _, challenge = self.post({"role": "publish", "nonce": nonce})
        bad = relay.pair_proof("ZZZZZZZZ", "phone", HOST, nonce, challenge["nonce"])
        answer = {"role": "publish", "nonce": nonce, "serverNonce": challenge["nonce"], "proof": bad}
        self.assertEqual(self.post(answer), (403, {"error": "mismatch"}))
        good = relay.pair_proof(state["code"], "phone", HOST, nonce, challenge["nonce"])
        self.assertEqual(self.post({**answer, "proof": good})[0], 403)

    def test_attempts_are_limited_then_pairing_closes(self):
        state = self.open_pairing()
        for _ in range(relay.MAX_PAIR_ATTEMPTS):
            self.assertEqual(self.pair("ZZZZZZZZ")[:2], (1, "relay-proof-mismatch"))
        self.assertEqual(self.pair(state["code"])[1:], (429, {"error": "locked"}))
        self.assertFalse((self.root / relay.PAIR_FILE).exists())
        self.assertEqual(self.pair(state["code"])[1:], (403, {"error": "not-pairing"}))
        self.assertEqual(self.post({"role": "read"})[0], 403)

    def test_code_is_single_use(self):
        state = self.open_pairing()
        self.assertEqual(self.pair(state["code"])[1], 200)
        self.assertEqual(self.pair(state["code"])[1:], (403, {"error": "not-pairing"}))
        # Desktop setup still works until the window ends.
        status, body = self.post({"role": "read"})
        self.assertEqual((status, body["readToken"]), (200, self.credentials["read"]))

    def test_new_pair_run_replaces_the_code(self):
        first = self.open_pairing()
        self.assertEqual(self.pair(first["code"])[1], 200)
        second = self.open_pairing()
        self.assertNotEqual(first["code"], second["code"])
        self.assertEqual(self.pair(second["code"])[1], 200)

    def test_window_expiry_closes_pairing(self):
        state = self.open_pairing()
        expired = dict(state, until=time.time() - 1)
        relay.save_json(self.root / relay.PAIR_FILE, expired)
        self.assertEqual(self.pair(state["code"])[1:], (403, {"error": "not-pairing"}))
        self.assertEqual(self.post({"role": "read"}), (403, {"error": "not-pairing"}))

    def test_challenge_expires(self):
        state = self.open_pairing()
        nonce = secrets.token_hex(16)
        _, challenge = self.post({"role": "publish", "nonce": nonce})
        self.server.pairing_state["challenge"] = (nonce, challenge["nonce"], time.time() - 1)
        proof = relay.pair_proof(state["code"], "phone", HOST, nonce, challenge["nonce"])
        answer = {"role": "publish", "nonce": nonce, "serverNonce": challenge["nonce"], "proof": proof}
        self.assertEqual(self.post(answer), (403, {"error": "mismatch"}))

    def test_pairing_file_must_be_private(self):
        state = self.open_pairing()
        os.chmod(self.root / relay.PAIR_FILE, 0o644)
        self.assertEqual(self.pair(state["code"])[1], 403)

    def test_other_tailscale_users_are_refused(self):
        state = self.open_pairing()
        nonce = secrets.token_hex(16)
        self.assertEqual(self.post({"role": "publish", "nonce": nonce}, owner="someone@else.com"),
                         (403, {"error": "forbidden"}))
        self.assertEqual(self.post({"role": "read"}, owner=None)[0], 403)
        self.assertEqual(self.pair(state["code"])[1], 200)

    def test_proof_depends_on_code_host_and_nonces(self):
        base = relay.pair_proof("ABCDEFGH", "relay", HOST, "a" * 32, "b" * 32)
        self.assertNotEqual(base, relay.pair_proof("ABCDEFGJ", "relay", HOST, "a" * 32, "b" * 32))
        self.assertNotEqual(base, relay.pair_proof("ABCDEFGH", "phone", HOST, "a" * 32, "b" * 32))
        self.assertNotEqual(base, relay.pair_proof("ABCDEFGH", "relay", "other.ts.net", "a" * 32, "b" * 32))
        self.assertNotEqual(base, relay.pair_proof("ABCDEFGH", "relay", HOST, "c" * 32, "b" * 32))
        self.assertEqual(base, relay.pair_proof("ABCDEFGH", "relay", HOST.upper(), "a" * 32, "b" * 32))


if __name__ == "__main__":
    unittest.main()
