"""Outbound-only MTA configuration, persistent DKIM and DNS instructions.

Postfix handles SMTP delivery. dkimpy signs the exact submitted message.
The API never returns a private key, and DNS checks never mutate DNS.
"""
from __future__ import annotations

import base64
import hashlib
import ipaddress
import re
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

import dkim
import dns.resolver
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

from core import HOST, MailError, DeliveryError, address, atomic_write, line, build_message

SELECTOR = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")


def fqdn(value):
    value = line(value, 253).lower().rstrip(".")
    if "." not in value or not HOST.fullmatch(value):
        raise MailError("invalid-dns-name")
    return value


@dataclass(frozen=True)
class DirectConfig:
    from_address: str
    from_name: str
    mta_name: str
    outbound_ip: str
    selector: str

    @classmethod
    def parse(cls, raw):
        if not isinstance(raw, dict) or set(raw) != set(cls.__dataclass_fields__):
            raise MailError("invalid-config")
        sender = address(raw["from_address"])
        name = fqdn(raw["mta_name"])
        try:
            if not isinstance(raw["outbound_ip"], str) or "%" in raw["outbound_ip"]:
                raise ValueError
            ip = ipaddress.ip_address(raw["outbound_ip"])
        except (ValueError, TypeError):
            raise MailError("invalid-outbound-ip") from None
        if not ip.is_global or ip.is_multicast or ip.is_reserved:
            raise MailError("outbound-ip-not-public")
        selector = line(raw["selector"], 63)
        if not SELECTOR.fullmatch(selector):
            raise MailError("invalid-dkim-selector")
        return cls(sender, line(raw["from_name"], 128), name, str(ip), selector)

    @property
    def domain(self):
        return self.from_address.rsplit("@", 1)[1]

    def redacted(self):
        return vars(self).copy()


class DKIMKeys:
    def __init__(self, directory):
        self.directory = Path(directory)

    def path(self, config):
        return self.directory / ("dkim-" + hashlib.sha256((config.selector + "." + config.domain).encode()).hexdigest() + ".pem")

    def get(self, config, *, create=False):
        path = self.path(config)
        if not path.exists():
            if not create:
                raise MailError("missing-dkim-key")
            key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
            data = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL,
                                     serialization.NoEncryption())
            atomic_write(path, data)
        if path.is_symlink() or path.stat().st_mode & 0o077 or path.stat().st_size > 8192:
            raise MailError("unsafe-dkim-key")
        data = path.read_bytes()
        try:
            key = serialization.load_pem_private_key(data, password=None)
        except (ValueError, TypeError):
            raise MailError("invalid-dkim-key") from None
        if not isinstance(key, rsa.RSAPrivateKey) or key.key_size < 2048:
            raise MailError("invalid-dkim-key")
        return key, data

    def public_record(self, config):
        key, _ = self.get(config)
        public = key.public_key().public_bytes(serialization.Encoding.DER,
                                               serialization.PublicFormat.SubjectPublicKeyInfo)
        return "v=DKIM1; k=rsa; p=" + base64.b64encode(public).decode("ascii")

    def sign(self, config, message):
        _, pem = self.get(config)
        signature = dkim.sign(
            message, config.selector.encode("ascii"), config.domain.encode("ascii"), pem,
            include_headers=[b"from", b"to", b"subject", b"date", b"message-id", b"mime-version", b"content-type", b"content-transfer-encoding"],
            canonicalize=(b"relaxed", b"relaxed"), linesep=b"\r\n",
        )
        return signature + message


def dns_records(config, keys):
    ip = ipaddress.ip_address(config.outbound_ip)
    family = "ip4" if ip.version == 4 else "ip6"
    dkim_value = keys.public_record(config)
    records = [
        {"type": "A" if ip.version == 4 else "AAAA", "name": config.mta_name,
         "value": str(ip), "note": "Set or merge the forward address for the confirmed outbound IP."},
        {"type": "TXT", "name": config.domain, "value": "v=spf1 " + family + ":" + str(ip) + " -all",
         "note": "Example for a dedicated sender domain only. Merge into existing SPF; never publish a second SPF policy."},
        {"type": "TXT", "name": config.selector + "._domainkey." + config.domain, "value": dkim_value,
         "chunks": [dkim_value[i:i+200] for i in range(0, len(dkim_value), 200)],
         "note": "Publish as one TXT record (multiple quoted strings if needed). Keep old selectors during rotation."},
        {"type": "TXT", "name": "_dmarc." + config.domain, "value": "v=DMARC1; p=none",
         "note": "Monitoring-only example if no effective policy exists. Never weaken existing or inherited DMARC."},
        {"type": "PTR", "name": ip.reverse_pointer, "value": config.mta_name + ".",
         "note": "Set at the IP provider; match the forward address and SMTP EHLO."},
    ]
    if config.mta_name != config.domain:
        records.append({"type": "TXT", "name": config.mta_name, "value": "v=spf1 " + family + ":" + str(ip) + " -all",
                        "note": "HELO SPF for null-envelope automated mail. Merge existing SPF; never publish two policies."})
    return records


def lookup(name, kind):
    resolver = dns.resolver.Resolver()
    resolver.timeout = 2
    resolver.lifetime = 3
    try:
        answer = resolver.resolve(name, kind, search=False)
    except (dns.resolver.NXDOMAIN, dns.resolver.NoAnswer):
        return []
    except (dns.exception.DNSException, OSError):
        raise MailError("dns-unavailable") from None
    if kind == "TXT":
        return [b"".join(item.strings).decode("ascii", "replace") for item in answer]
    return [str(item).rstrip(".").lower() for item in answer]


def check_dns(config, keys, resolve=lookup):
    """Report concrete comparisons, not a claim of full SPF/DMARC validation."""
    records = dns_records(config, keys)
    results = []
    for index, record in enumerate(records):
        try:
            values = resolve(record["name"], record["type"])
            expected = record["value"].rstrip(".")
            if index in (1, 5):
                policies = [v for v in values if v.lower().startswith("v=spf1")]
                # Exact IP term is only a local check; includes/redirect and
                # qualifiers/order can affect the real SPF result.
                status = "review" if len(policies) == 1 else "missing" if not policies else "conflict"
                if len(policies) == 1 and policies[0] == expected:
                    status = "matches-example"
                values = policies
            elif index == 3:
                values = [v for v in values if v.lower().startswith("v=dmarc1")]
                status = "review" if len(values) == 1 else "missing-or-inherited" if not values else "conflict"
            elif index == 2:
                status = "match" if len(values) == 1 and values[0] == expected else "missing" if not values else "review"
            else:
                if index == 0:
                    values = [str(ipaddress.ip_address(v)) for v in values]
                status = "match" if expected in values else "missing" if not values else "mismatch"
                if index == 4 and len(values) != 1 and values:
                    status = "review"
            results.append({"name": record["name"], "type": record["type"], "status": status,
                            "observed": [v[:2048] for v in values[:16]]})
        except (MailError, ValueError):
            results.append({"name": record["name"], "type": record["type"], "status": "unavailable", "observed": []})
    return results


def handoff(config, job, keys, submit=None):
    """Submit to a local, outbound-only Postfix queue via sendmail.

    Success means local handoff only, not remote SMTP acceptance or receipt.
    No untrusted arguments can become command options.
    """
    if job.get("expires", time.time() + 600) <= time.time() + 360:
        raise DeliveryError("insufficient-delivery-lifetime", False)
    data = keys.sign(config, build_message(config, job).as_bytes())
    # Null envelope sender prevents undeliverable DSNs building up for an
    # installation with no inbound mailbox. From header remains aligned.
    # Postfix accepts -f <> for the null reverse path.
    args = ["/usr/sbin/sendmail", "-i", "-f", "<>", "--", address(job["recipient"])]
    if submit is None:
        submit = subprocess.run
    try:
        result = submit(args, input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        timeout=15, check=False)
    except (OSError, subprocess.TimeoutExpired):
        raise DeliveryError("mta-unavailable", True) from None
    if result.returncode:
        raise DeliveryError("mta-handoff-failed", True)
