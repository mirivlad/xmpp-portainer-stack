import os
import socketserver
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from core import DeliveryError, MailError, SMTPConfig, Store, address, deliver


def raw(**changes):
    return {
        "host": "localhost", "port": 587, "security": "starttls",
        "username": "relay-user", "password": "fixture-relay-secret",
        "from_address": "noreply@example.org", "from_name": "XMPP Test",
    } | changes


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.now = 1800000000
        self.store = Store(self.root / "state", self.root / "keys", lambda: self.now)
        self.store.configure(raw())

    def job(self, ttl=7200):
        return self.store.enqueue("reset", "user@example.org", "Reset", "private-fixture-token", self.now + ttl)

    def test_encrypted_state_and_restart(self):
        jid = self.job()
        config = self.store.config_path.read_bytes()
        job = (self.store.spool / (jid + ".enc")).read_bytes()
        self.assertNotIn(b"fixture-relay-secret", config)
        self.assertNotIn(b"private-fixture-token", job)
        self.assertNotIn(b"user@example.org", job)
        self.assertNotIn("password", self.store.config().redacted())
        self.assertNotIn("fixture-relay-secret", repr(self.store.config()))
        self.assertEqual(self.store.config_path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.store.key_path.stat().st_mode & 0o777, 0o600)
        reopened = Store(self.root / "state", self.root / "keys", lambda: self.now)
        self.assertEqual(reopened.status()["queued"], 1)
        self.assertEqual(reopened.config().password, "fixture-relay-secret")

    def test_missing_and_wrong_key_fail_closed(self):
        self.job()
        old = self.store.config_path.read_bytes()
        key = self.store.key_path.read_bytes()
        self.store.key_path.unlink()
        with self.assertRaisesRegex(MailError, "missing-encryption-key"):
            Store(self.root / "state", self.root / "keys")
        self.assertFalse(self.store.key_path.exists())
        from cryptography.fernet import Fernet
        self.store.key_path.write_bytes(Fernet.generate_key())
        os.chmod(self.store.key_path, 0o600)
        with self.assertRaisesRegex(MailError, "unreadable-state"):
            Store(self.root / "state", self.root / "keys")
        self.assertEqual(old, self.store.config_path.read_bytes())
        self.store.key_path.write_bytes(key)

    def test_attempt_retry_and_terminal_scrubbing(self):
        jid = self.job()
        calls = []
        def transient(config, job):
            calls.append(job["message_id"])
            raise DeliveryError("smtp-unavailable", True)
        self.assertTrue(self.store.run_one(transient))
        self.assertEqual(self.store.status()["retrying"], 1)
        self.assertFalse(self.store.run_one(transient))
        self.now += 60
        self.assertTrue(self.store.run_one(lambda config, job: calls.append(job["message_id"])))
        self.assertEqual(calls[0], calls[1])
        self.assertEqual(self.store.status()["accepted"], 1)
        job = self.store.read(self.store.spool / (jid + ".enc"))
        self.assertNotIn("body", job)
        self.assertNotIn("recipient", job)
        self.assertEqual(job["attempts"], 2)

    def test_queue_does_not_wait_on_smtp(self):
        jid = self.job()
        entered = threading.Event()
        release = threading.Event()
        def slow(*args):
            entered.set()
            if not release.wait(5):
                raise DeliveryError("smtp-unavailable", True)
        t = threading.Thread(target=self.store.run_one, args=(slow,))
        t.start()
        self.assertTrue(entered.wait(2))
        try:
            self.job()
            self.assertEqual(self.store.status()["queued"], 1)
            with self.assertRaisesRegex(MailError, "job-in-flight"):
                self.store.cancel(jid)
            self.assertFalse(self.store.run_one(slow))
        finally:
            release.set()
            t.join(5)
        self.assertFalse(t.is_alive())
        self.assertEqual(self.store.status()["accepted"], 1)

    def test_expiry_and_cancel(self):
        self.job(10)
        jid = self.job()
        self.assertTrue(self.store.cancel(jid))
        self.assertFalse(self.store.cancel(jid))
        self.now += 10
        self.assertFalse(self.store.run_one(lambda *a: self.fail("expired message sent")))
        self.assertEqual(sum(self.store.status().values()), 0)
        with self.assertRaisesRegex(MailError, "invalid-job"):
            self.store.cancel("../smtp")

    def test_config_change_invalidates_queued_delivery(self):
        self.job()
        self.store.configure(raw())
        self.assertEqual(self.store.status()["queued"], 1)
        self.store.configure(raw(host="relay.example.org"))
        self.assertTrue(self.store.run_one(lambda *a: self.fail("old job sent using new config")))
        self.assertEqual(self.store.status()["failed"], 1)

    def test_permanent_failure_and_bound(self):
        self.job()
        with patch("core.MAX_JOBS", 1):
            with self.assertRaisesRegex(MailError, "queue-full"):
                self.job()
        def fail(*args):
            raise DeliveryError("smtp-authentication", False)
        self.store.run_one(fail)
        self.assertEqual(self.store.status()["failed"], 1)
        self.assertFalse(self.store.run_one(fail))

    def test_retry_limit(self):
        self.job(86400)
        def fail(*args):
            raise DeliveryError("smtp-unavailable", True)
        for _ in range(5):
            self.assertTrue(self.store.run_one(fail))
            self.now += 3600
        self.assertEqual(self.store.status()["failed"], 1)
        self.assertFalse(self.store.run_one(fail))

    def test_input_validation(self):
        for v in ("x@example.org\r\nBcc: other@example.org", "a..b@example.org", "a@bad_domain", "a@localhost", "@example.org"):
            with self.subTest(v=v), self.assertRaises(MailError):
                address(v)
        self.assertEqual(address("user@пример.рф"), "user@xn--e1afmkfd.xn--p1ai")
        for changes in ({"security": "plain"}, {"port": True}, {"host": "https://relay"}, {"username": ""}, {"from_name": "bad\r\nBcc: x"}):
            with self.subTest(changes=changes), self.assertRaises(MailError):
                SMTPConfig.parse(raw(**changes))
        with self.assertRaises(MailError):
            self.store.enqueue("reset", "user@example.org", "subject\nBcc", "text", self.now + 60)


class Sink(socketserver.StreamRequestHandler):
    """Minimal controlled SMTP sink for wire-level TLS regression tests."""
    def setup(self):
        super().setup()
        self.secure = False
        if self.server.implicit:
            self.upgrade()

    def upgrade(self):
        self.rfile.close()
        self.wfile.close()
        self.connection = self.server.context.wrap_socket(self.connection, server_side=True)
        self.rfile = self.connection.makefile("rb")
        self.wfile = self.connection.makefile("wb")
        self.secure = True

    def finish(self):
        try:
            super().finish()
        finally:
            if self.secure:
                self.connection.close()

    def send(self, line):
        self.wfile.write(line + b"\r\n")
        self.wfile.flush()

    def handle(self):
        self.send(b"220 localhost fixture")
        while True:
            data = self.rfile.readline(65536)
            if not data:
                return
            cmd = data.split(None, 1)[0].upper()
            self.server.commands.append((cmd, self.secure))
            if cmd == b"EHLO":
                if self.secure:
                    self.send(b"250-localhost")
                    self.send(b"250 AUTH PLAIN")
                elif self.server.starttls:
                    self.send(b"250-localhost")
                    self.send(b"250 STARTTLS")
                else:
                    self.send(b"250 localhost")
            elif cmd == b"STARTTLS":
                self.send(b"220 Ready")
                self.upgrade()
            elif cmd == b"AUTH":
                self.send(b"235 authenticated")
            elif cmd in (b"MAIL", b"RCPT"):
                self.send(b"250 OK")
            elif cmd == b"DATA":
                self.send(b"354 go ahead")
                lines = []
                while True:
                    line = self.rfile.readline(65536)
                    if line in (b".\r\n", b""):
                        break
                    lines.append(line)
                self.server.messages.append(b"".join(lines))
                self.send(b"250 accepted")
            elif cmd == b"QUIT":
                self.send(b"221 bye")
                return
            else:
                self.send(b"250 OK")


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True
    def handle_error(self, request, client_address):
        # Expected peer abort on negative TLS certificate tests.
        pass


class WireTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cert = Path(cls.tmp.name) / "cert.pem"
        key = Path(cls.tmp.name) / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                        "-keyout", str(key), "-out", str(cert)], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.server_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.server_context.load_cert_chain(cert, key)
        cls.client_context = ssl.create_default_context(cafile=str(cert))

    def server(self, implicit=False, starttls=True):
        server = Server(("127.0.0.1", 0), Sink)
        server.context = self.server_context
        server.implicit = implicit
        server.starttls = starttls
        server.commands = []
        server.messages = []
        t = threading.Thread(target=server.serve_forever, daemon=True)
        t.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def send(self, server, security="starttls", context=None, **changes):
        config = SMTPConfig.parse(raw(port=server.server_address[1], security=security, **changes))
        deliver(config, {"recipient": "user@example.org", "subject": "Test",
                         "body": "fixture message", "created": int(time.time()),
                         "message_id": "<fixture@example.org>"}, context=context, timeout=3)

    def test_starttls_and_auth(self):
        server = self.server()
        self.send(server, context=self.client_context)
        self.assertIn((b"STARTTLS", False), server.commands)
        self.assertIn((b"AUTH", True), server.commands)
        self.assertIn((b"DATA", True), server.commands)
        self.assertIn(b"fixture message", server.messages[0])
        self.assertNotIn(b"fixture-relay-secret", server.messages[0])

    def test_implicit_tls_no_auth(self):
        server = self.server(implicit=True)
        self.send(server, "tls", self.client_context, username="", password="")
        self.assertIn((b"DATA", True), server.commands)
        self.assertFalse(any(c == b"AUTH" for c, _ in server.commands))

    def test_starttls_missing_no_fallback(self):
        server = self.server(starttls=False)
        with self.assertRaisesRegex(DeliveryError, "smtp-required-feature"):
            self.send(server, context=self.client_context)
        self.assertFalse(any(c in (b"AUTH", b"MAIL", b"DATA") for c, _ in server.commands))

    def test_untrusted_certificate_no_credentials(self):
        server = self.server()
        with self.assertRaisesRegex(DeliveryError, "tls-certificate"):
            self.send(server)
        self.assertFalse(any(c in (b"AUTH", b"MAIL", b"DATA") for c, _ in server.commands))

    def test_hostname_mismatch(self):
        server = self.server()
        with self.assertRaisesRegex(DeliveryError, "tls-certificate"):
            self.send(server, context=self.client_context, host="127.0.0.1")
        self.assertFalse(any(c in (b"AUTH", b"MAIL", b"DATA") for c, _ in server.commands))

    def test_unverified_context_refused(self):
        server = self.server()
        with self.assertRaisesRegex(DeliveryError, "unsafe-tls-context"):
            self.send(server, context=ssl._create_unverified_context())
        self.assertEqual(server.commands, [])


if __name__ == "__main__":
    unittest.main()
