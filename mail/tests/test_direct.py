import base64
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace

import dkim
from cryptography.hazmat.primitives import serialization

from core import DeliveryError, MailError, build_message
from direct import DKIMKeys, DirectConfig, check_dns, dns_records, handoff


def config(**changes):
    return DirectConfig.parse({
        "from_address": "noreply@xmpp.example.org", "from_name": "XMPP",
        "mta_name": "mail.xmpp.example.org", "outbound_ip": "8.8.8.8",
        "selector": "xmpp",
    } | changes)


def job():
    return {
        "recipient": "user@example.org", "subject": "Verification",
        "body": "Fixture confirmation link", "created": int(time.time()),
        "message_id": "<fixture@xmpp.example.org>",
    }


class DirectTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.keys = DKIMKeys(self.root)
        self.config = config()
        self.keys.get(self.config, create=True)

    def test_mode_switch_and_distinct_handoff_status(self):
        from core import Store
        now = int(time.time())
        state, keys = self.root / "state", self.root / "keys"
        external = Store(state, keys, lambda: now)
        external.configure({
            "host": "relay.example.org", "port": 587, "security": "starttls",
            "username": "", "password": "", "from_address": "noreply@example.org",
            "from_name": "XMPP",
        })
        old = external.enqueue("reset", "user@example.org", "Reset", "Fixture", now + 60)
        direct = Store(state, keys, lambda: now, mode=1)
        self.assertEqual(direct.job_status(old)["error"], "mode-changed")
        self.assertIsNone(direct.config())
        direct.configure(vars(self.config))
        first = DKIMKeys(direct.keys).public_record(self.config)
        new = direct.enqueue("test", "user@example.org", "Test", "Fixture", now + 60)
        self.assertTrue(direct.run_one(lambda *a: None))
        self.assertEqual(direct.job_status(new)["status"], "handed_off")
        self.assertEqual(direct.status()["accepted"], 0)
        self.assertEqual(direct.status()["handed_off"], 1)
        pending = direct.enqueue("verify", "user@example.org", "Test", "Fixture", now + 60)
        reloaded = Store(state, keys, lambda: now, mode=1)
        self.assertEqual(DKIMKeys(reloaded.keys).public_record(self.config), first)
        external = Store(state, keys, lambda: now)
        self.assertEqual(external.job_status(pending)["error"], "mode-changed")
        self.assertEqual(external.config().host, "relay.example.org")
        direct = Store(state, keys, lambda: now, mode=1)
        self.assertFalse(direct.run_one(lambda *a: self.fail("stale job delivered")))
        DKIMKeys(direct.keys).path(self.config).unlink()
        with self.assertRaisesRegex(MailError, "missing-dkim-key"):
            Store(state, keys, lambda: now, mode=1)

    def test_persistent_key_and_rotation(self):
        first = self.keys.public_record(self.config)
        self.assertEqual(self.keys.path(self.config).stat().st_mode & 0o777, 0o600)
        self.assertEqual(DKIMKeys(self.root).public_record(self.config), first)
        other = config(selector="xmpp-next")
        self.keys.get(other, create=True)
        self.assertNotEqual(self.keys.public_record(other), first)
        self.assertEqual(self.keys.public_record(self.config), first)
        with self.assertRaisesRegex(MailError, "missing-dkim-key"):
            self.keys.public_record(config(selector="absent"))

    def test_real_dkim_signature(self):
        unsigned = build_message(self.config, job()).as_bytes()
        signed = self.keys.sign(self.config, unsigned)
        record = self.keys.public_record(self.config)
        def resolve(name, timeout=5):
            self.assertEqual(name, b"xmpp._domainkey.xmpp.example.org.")
            return record.encode("ascii")
        self.assertTrue(dkim.verify(signed, dnsfunc=resolve))
        self.assertFalse(dkim.verify(signed.replace(b"Fixture confirmation link", b"Tampered confirmation link"), dnsfunc=resolve))
        public = serialization.load_der_public_key(base64.b64decode(record.split("p=", 1)[1]))
        self.assertEqual(public.key_size, 2048)
        self.assertNotIn("PRIVATE KEY", record)

    def test_dns_instructions(self):
        rows = dns_records(self.config, self.keys)
        self.assertEqual(rows[0]["name"], "mail.xmpp.example.org")
        self.assertEqual(rows[0]["type"], "A")
        self.assertEqual(rows[1]["value"], "v=spf1 ip4:8.8.8.8 -all")
        self.assertEqual("".join(rows[2]["chunks"]), rows[2]["value"])
        self.assertTrue(all(len(chunk) <= 255 for chunk in rows[2]["chunks"]))
        self.assertEqual(rows[3]["name"], "_dmarc.xmpp.example.org")
        self.assertEqual(rows[4]["name"], "8.8.8.8.in-addr.arpa")
        self.assertEqual(rows[5]["name"], self.config.mta_name)
        self.assertEqual(len(dns_records(config(mta_name=self.config.domain), self.keys)), 5)
        v6 = config(outbound_ip="2606:4700:4700::1111")
        self.assertEqual(dns_records(v6, self.keys)[0]["type"], "AAAA")

    def test_dns_does_not_claim_complex_policy_pass(self):
        expected = dns_records(self.config, self.keys)
        answers = {(r["name"], r["type"]): [r["value"].rstrip(".")] for r in expected}
        answers[(self.config.domain, "TXT")] = ["v=spf1 include:example.org -all"]
        answers[("_dmarc." + self.config.domain, "TXT")] = ["v=DMARC1; p=reject"]
        result = check_dns(self.config, self.keys, lambda n, t: answers.get((n, t), []))
        self.assertEqual([x["status"] for x in result], ["match", "review", "match", "review", "match", "matches-example"])
        answers[(self.config.domain, "TXT")].append("v=spf1 -all")
        self.assertEqual(check_dns(self.config, self.keys, lambda n, t: answers.get((n, t), []))[1]["status"], "conflict")
        def unavailable(*args):
            raise MailError("dns-unavailable")
        self.assertTrue(all(x["status"] == "unavailable" for x in check_dns(self.config, self.keys, unavailable)))

    def test_reject_unsafe_configuration(self):
        for changes in ({"outbound_ip": "192.168.1.1"}, {"outbound_ip": "127.0.0.1"},
                        {"outbound_ip": "224.0.0.1"}, {"mta_name": "host\ncommand"},
                        {"selector": "../private"}, {"from_address": "a@bad_domain"}):
            with self.subTest(changes=changes), self.assertRaises(MailError):
                config(**changes)

    def test_handoff_signed_and_bounded(self):
        calls = []
        def submit(args, **kwargs):
            calls.append((args, kwargs))
            return SimpleNamespace(returncode=0)
        handoff(self.config, job(), self.keys, submit=submit)
        args, kwargs = calls[0]
        self.assertEqual(args[-2:], ["--", "user@example.org"])
        self.assertEqual(kwargs["timeout"], 15)
        self.assertTrue(dkim.verify(kwargs["input"], dnsfunc=lambda *a, **k: self.keys.public_record(self.config).encode()))
        with self.assertRaisesRegex(DeliveryError, "mta-handoff-failed"):
            handoff(self.config, job(), self.keys, submit=lambda *a, **k: SimpleNamespace(returncode=1))
        def timeout(*a, **k):
            raise subprocess.TimeoutExpired("sendmail", 15)
        with self.assertRaisesRegex(DeliveryError, "mta-unavailable"):
            handoff(self.config, job(), self.keys, submit=timeout)


if __name__ == "__main__":
    unittest.main()
