import http.client
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

from core import Store
from worker import InternalServer, MAX_REQUEST

TOKEN = "a" * 64


class ApiTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.store = Store(root / "state", root / "keys")
        self.server = InternalServer(("127.0.0.1", 0), self.store, TOKEN)
        self.addCleanup(self.server.server_close)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.thread.join, 3)
        self.addCleanup(self.server.shutdown)

    def request(self, method, path, body=None, token=TOKEN, headers=None):
        h = {} if token is None else {"Authorization": "Bearer " + token}
        if isinstance(body, dict):
            body = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
        h.update(headers or {})
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=3)
        try:
            connection.request(method, path, body=body, headers=h)
            response = connection.getresponse()
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def configure(self):
        return self.request("PUT", "/v1/config", {
            "host": "relay.example.org", "port": 587, "security": "starttls",
            "username": "relay", "password": "fixture-password",
            "from_address": "noreply@example.org", "from_name": "XMPP",
        })

    def job(self):
        return {
            "kind": "verify", "recipient": "private@example.org",
            "subject": "Verification", "body": "private-token",
            "expires": int(time.time()) + 600,
        }

    def test_auth_required(self):
        for method, path in (("GET", "/v1/status"), ("GET", "/v1/config"),
                             ("PUT", "/v1/config"), ("POST", "/v1/jobs"),
                             ("DELETE", "/v1/jobs/" + "f" * 32)):
            for token in (None, "b" * 64):
                self.assertEqual(self.request(method, path, token=token), (401, {"error": "unauthorized"}))

    def test_config_and_queue(self):
        self.assertEqual(self.request("GET", "/v1/config"), (200, {"config": None}))
        self.assertEqual(self.request("POST", "/v1/jobs", self.job())[0], 409)
        status, cfg = self.configure()
        self.assertEqual(status, 200)
        self.assertTrue(cfg["config"]["password_set"])
        self.assertNotIn("password", cfg["config"])
        self.assertNotIn("fixture-password", json.dumps(self.request("GET", "/v1/config")))
        status, result = self.request("POST", "/v1/jobs", self.job())
        self.assertEqual(status, 202)
        path = "/v1/jobs/" + result["id"]
        status, job = self.request("GET", path)
        self.assertEqual(status, 200)
        self.assertEqual(job["status"], "queued")
        for secret in ("private@example.org", "private-token", "Verification"):
            self.assertNotIn(secret, json.dumps(job))
        self.assertEqual(self.request("GET", "/v1/status")[1]["queue"]["queued"], 1)
        self.assertEqual(self.request("DELETE", path), (200, {"cancelled": True}))
        self.assertEqual(self.request("GET", path)[0], 404)

    def test_direct_dns_api_and_private_key_isolation(self):
        # Exercise the internal boundary without starting a real MTA.
        root = Path(self.temp.name)
        self.server.store = Store(root / "direct-state", root / "direct-keys", mode=1)
        self.assertEqual(self.request("GET", "/v1/status")[1]["mode"], 1)
        self.assertEqual(self.request("GET", "/v1/dns")[0], 409)
        self.assertEqual(self.request("GET", "/v1/dns", token=None)[0], 401)
        cfg = {"from_address": "noreply@xmpp.example.org", "from_name": "XMPP",
               "mta_name": "mail.xmpp.example.org", "outbound_ip": "8.8.8.8", "selector": "xmpp"}
        self.assertEqual(self.request("PUT", "/v1/config", cfg), (200, {"config": cfg}))
        status, response = self.request("GET", "/v1/dns")
        self.assertEqual(status, 200)
        self.assertEqual(len(response["records"]), 6)
        public = response["records"][2]["value"]
        self.assertTrue(public.startswith("v=DKIM1; k=rsa; p="))
        private = next((root / "direct-keys").glob("dkim-*.pem")).read_text()
        self.assertNotIn(private, json.dumps(response))
        self.assertNotIn("PRIVATE KEY", json.dumps(response))
        self.assertEqual(self.request("GET", "/v1/config")[1]["config"], cfg)
        from unittest.mock import patch
        with patch("direct.check_dns", return_value=[{"status": "review"}]):
            self.assertEqual(self.request("GET", "/v1/dns/check"), (200, {"checks": [{"status": "review"}]}))

    def test_dns_api_not_available_in_relay_mode(self):
        self.assertEqual(self.request("GET", "/v1/dns")[0], 409)
        self.assertEqual(self.request("GET", "/v1/dns/check")[0], 409)

    def test_password_keep_replace_clear(self):
        self.assertEqual(self.configure()[0], 200)
        cfg = self.store.config()
        raw = dict(vars(cfg), password="", password_action="keep")
        self.assertEqual(self.request("PUT", "/v1/config", raw)[0], 200)
        self.assertEqual(self.store.config().password, "fixture-password")
        self.assertEqual(self.request("PUT", "/v1/config", raw | {"host": "other.example.org"})[0], 400)
        self.assertEqual(self.store.config().host, "relay.example.org")
        self.assertEqual(self.request("PUT", "/v1/config", raw | {"password_action": "replace", "password": "replacement"})[0], 200)
        self.assertEqual(self.store.config().password, "replacement")
        self.assertEqual(self.request("PUT", "/v1/config", raw | {"password_action": "clear", "username": ""})[0], 200)
        self.assertEqual(self.store.config().password, "")

    def test_invalid_requests(self):
        self.configure()
        self.assertEqual(self.request("POST", "/v1/jobs", b"{}", headers={"Content-Type": "text/plain"})[0], 400)
        self.assertEqual(self.request("POST", "/v1/jobs", b"[]", headers={"Content-Type": "application/json"})[0], 400)
        self.assertEqual(self.request("POST", "/v1/jobs", b"x", headers={"Content-Type": "application/json", "Content-Length": str(MAX_REQUEST + 1)})[0], 413)
        self.assertEqual(self.request("POST", "/v1/jobs", self.job() | {"unexpected": True})[0], 400)
        self.assertEqual(self.request("POST", "/v1/jobs", self.job() | {"recipient": "x@example.org\r\nBcc: other@example.org"})[0], 400)
        self.assertEqual(self.request("GET", "/v1/config?password=true")[0], 404)
        self.assertEqual(self.request("GET", "/v1/jobs/../../smtp.enc")[0], 404)


class ModeTests(unittest.TestCase):
    def test_disabled_has_no_state_or_secrets(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            result = subprocess.run([sys.executable, str(Path(__file__).resolve().parents[1] / "worker.py")],
                                    env=os.environ | {"ALLOW_EMAIL_NOTIFY": "0", "MAIL_STATE_DIR": str(state), "MAIL_SERVICE_TOKEN_FILE": "/nonexistent"},
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0)
            self.assertFalse(state.exists())

    def test_disabled_invalidates_queued_mail_and_preserves_settings(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            store = Store(root / "state", root / "keys")
            cfg = {"host": "relay.example.org", "port": 587, "security": "starttls",
                   "username": "relay", "password": "fixture-password",
                   "from_address": "noreply@example.org", "from_name": "XMPP"}
            store.configure(cfg)
            job = store.enqueue("reset", "user@example.org", "Reset", "Fixture", int(time.time()) + 600)
            result = subprocess.run([sys.executable, str(Path(__file__).resolve().parents[1] / "worker.py")],
                env=os.environ | {"ALLOW_EMAIL_NOTIFY": "0", "MAIL_STATE_DIR": str(root / "state"),
                                  "MAIL_KEY_DIR": str(root / "keys"), "MAIL_SERVICE_TOKEN_FILE": "/nonexistent"},
                capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0)
            reloaded = Store(root / "state", root / "keys")
            self.assertEqual(reloaded.job_status(job)["error"], "mode-disabled")
            self.assertEqual(reloaded.config().password, "fixture-password")
            self.assertFalse(reloaded.run_one(lambda *args: self.fail("stale job delivered")))

    def test_invalid_mode_fails_closed(self):
        result = subprocess.run([sys.executable, str(Path(__file__).resolve().parents[1] / "worker.py")],
                                env=os.environ | {"ALLOW_EMAIL_NOTIFY": "9"}, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
