"""Private, single-worker durable outbound mail core.

No SMTP connection is performed in the Prosody event loop. This module has
no public listener and does not authorize account operations.
"""
from __future__ import annotations

import email.policy
import json
import os
import re
import secrets
import smtplib
import ssl
import tempfile
import threading
import time
from dataclasses import dataclass, field
from email.message import EmailMessage
from email.utils import formatdate, make_msgid
from pathlib import Path
from typing import Callable

from cryptography.fernet import Fernet, InvalidToken

MAX_JOBS = 1000
MAX_ATTEMPTS = 5
MAX_TTL = 172800
MAX_BODY = 32768
MAX_STATE = 2 * 1024 * 1024
JOB_ID = re.compile(r"[0-9a-f]{32}\Z")
LOCAL = re.compile(r"[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+\Z")
HOST = re.compile(r"(?=.{1,253}\Z)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\Z")
KINDS = frozenset({"verify", "reset", "email-change", "security", "welcome", "test"})
RETRY = (60, 300, 900, 3600)


class MailError(Exception):
    """Only fixed, non-sensitive error categories may cross this boundary."""


def line(value, limit):
    if not isinstance(value, str) or not value or len(value) > limit or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise MailError("invalid-field")
    return value


def address(value):
    value = line(value, 254)
    local, sep, domain = value.rpartition("@")
    if not sep or not LOCAL.fullmatch(local) or len(local) > 64 or local.startswith(".") or local.endswith(".") or ".." in local:
        raise MailError("invalid-address")
    try:
        domain = domain.encode("idna").decode("ascii").lower()
    except UnicodeError:
        raise MailError("invalid-address") from None
    if not HOST.fullmatch(domain) or "." not in domain:
        raise MailError("invalid-address")
    return local + "@" + domain


@dataclass(frozen=True)
class SMTPConfig:
    host: str
    port: int
    security: str
    username: str
    password: str = field(repr=False)
    from_address: str
    from_name: str

    @classmethod
    def parse(cls, raw):
        if not isinstance(raw, dict) or set(raw) != set(cls.__dataclass_fields__):
            raise MailError("invalid-config")
        host = line(raw["host"], 253)
        if not HOST.fullmatch(host):
            raise MailError("invalid-host")
        port = raw["port"]
        if type(port) is not int or not 1 <= port <= 65535:
            raise MailError("invalid-port")
        security = raw["security"]
        if security not in ("starttls", "tls"):
            raise MailError("invalid-security")
        username, password = raw["username"], raw["password"]
        if not isinstance(username, str) or not isinstance(password, str) or bool(username) != bool(password):
            raise MailError("invalid-credentials")
        if username:
            line(username, 320)
            line(password, 1024)
        return cls(host.lower(), port, security, username, password,
                   address(raw["from_address"]), line(raw["from_name"], 128))

    def redacted(self):
        return {k: v for k, v in vars(self).items() if k != "password"} | {"password_set": bool(self.password)}


def atomic_write(path, data):
    path = Path(path)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.replace(tmp, path)
        dfd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def private_dir(path):
    path = Path(path)
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise MailError("unsafe-storage-permissions")
    return path


class Store:
    """Encrypted, atomic state. One process only; one lock for state changes."""

    def __init__(self, state_dir, key_dir, clock=time.time, *, mode=2):
        if mode not in (1, 2):
            raise MailError("invalid-mode")
        self.mode = mode
        self.state = private_dir(state_dir)
        self.keys = private_dir(key_dir)
        self.spool = private_dir(self.state / "queue")
        self.clock = clock
        self.lock = threading.RLock()
        self.delivery_lock = threading.Lock()
        self.inflight = None
        self.config_path = self.state / ("smtp.enc" if mode == 2 else "direct.enc")
        self.mode_path = self.state / "mode.enc"
        self.key_path = self.keys / "mail.key"
        if not self.key_path.exists():
            if any(self.state.glob("*.enc")) or any(self.spool.iterdir()):
                raise MailError("missing-encryption-key")
            atomic_write(self.key_path, Fernet.generate_key())
        if self.key_path.is_symlink() or self.key_path.stat().st_mode & 0o077 or self.key_path.stat().st_size != 44:
            raise MailError("unsafe-key-permissions")
        try:
            self.cipher = Fernet(self.key_path.read_bytes())
        except (ValueError, OSError):
            raise MailError("invalid-encryption-key") from None
        # Refuse a wrong key before changing any existing encrypted state.
        if self.config_path.exists():
            config = self.config()
            if mode == 1:
                from direct import DKIMKeys
                DKIMKeys(self.keys).get(config)
        for path in self.spool.glob("*.enc"):
            self.read(path)
        # Reopening in a different active mode invalidates queued delivery
        # before any network operation, including a later switch back.
        if self.mode_path.exists():
            previous = self.read(self.mode_path)
            if previous not in (0, 1, 2):
                raise MailError("invalid-mode-state")
        else:
            previous = 2 if (self.state / "smtp.enc").exists() else mode
        if previous != mode:
            for path, job in self.jobs():
                if job["status"] in ("queued", "retrying"):
                    job["status"] = "failed"
                    job["error"] = "mode-changed"
                    for key in ("recipient", "subject", "body"):
                        job.pop(key, None)
                    self.write(path, job)
        self.write(self.mode_path, mode)

    def disable(self):
        with self.lock:
            for path, job in self.jobs():
                if job["status"] in ("queued", "retrying"):
                    job["status"] = "failed"
                    job["error"] = "mode-disabled"
                    for key in ("recipient", "subject", "body"):
                        job.pop(key, None)
                    self.write(path, job)
            self.write(self.mode_path, 0)

    def read(self, path):
        try:
            if path.is_symlink() or path.stat().st_size > MAX_STATE or path.stat().st_mode & 0o077:
                raise MailError("unsafe-state")
            return json.loads(self.cipher.decrypt(path.read_bytes()))
        except (InvalidToken, ValueError, OSError):
            raise MailError("unreadable-state") from None

    def write(self, path, value):
        data = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
        if len(data) > MAX_STATE // 2:
            raise MailError("state-too-large")
        atomic_write(path, self.cipher.encrypt(data))

    def config(self):
        with self.lock:
            if not self.config_path.exists():
                return None
            return self.config_record()[0]

    def config_record(self):
        record = self.read(self.config_path)
        if not isinstance(record, dict) or set(record) != {"config", "revision"} or not isinstance(record["revision"], str) or not JOB_ID.fullmatch(record["revision"]):
            raise MailError("invalid-config-state")
        parser = SMTPConfig
        if self.mode == 1:
            from direct import DirectConfig
            parser = DirectConfig
        return parser.parse(record["config"]), record["revision"]

    def configure(self, raw):
        if self.mode == 1:
            from direct import DirectConfig, DKIMKeys
            config = DirectConfig.parse(raw)
        else:
            config = SMTPConfig.parse(raw)
        with self.lock:
            if self.config_path.exists() and self.config() == config:
                if self.mode == 1:
                    DKIMKeys(self.keys).get(config)
                return config.redacted()
            if self.mode == 1:
                DKIMKeys(self.keys).get(config, create=True)
            # Queued messages are bound to their original configuration.
            # A crash during a config change must never send them via a new relay.
            self.write(self.config_path, {"config": vars(config), "revision": secrets.token_hex(16)})
        return config.redacted()

    def jobs(self):
        for path in sorted(self.spool.glob("*.enc")):
            yield path, self.read(path)

    def purge_expired(self):
        with self.lock:
            now = self.clock()
            for path, job in self.jobs():
                if job["expires"] <= now and job["id"] != self.inflight:
                    path.unlink()

    def enqueue(self, kind, recipient, subject, body, expires):
        if not isinstance(kind, str) or kind not in KINDS:
            raise MailError("invalid-kind")
        recipient = address(recipient)
        subject = line(subject, 180)
        if not isinstance(body, str) or not body or len(body.encode()) > MAX_BODY:
            raise MailError("invalid-body")
        now = int(self.clock())
        if type(expires) is not int or not now < expires <= now + MAX_TTL:
            raise MailError("invalid-expiry")
        with self.lock:
            if self.config() is None:
                raise MailError("smtp-not-configured")
            _, revision = self.config_record()
            self.purge_expired()
            if sum(1 for _ in self.spool.glob("*.enc")) >= MAX_JOBS:
                raise MailError("queue-full")
            job_id = secrets.token_hex(16)
            job = dict(id=job_id, kind=kind, recipient=recipient, subject=subject,
                       body=body, expires=expires, created=now, attempts=0,
                       next_attempt=now, status="queued", error=None,
                       config_revision=revision,
                       message_id=make_msgid(idstring=job_id, domain=self.config().from_address.rsplit("@", 1)[1]))
            self.write(self.spool / (job_id + ".enc"), job)
            return job_id

    def status(self):
        with self.lock:
            self.purge_expired()
            result = {"queued": 0, "retrying": 0, "failed": 0, "accepted": 0, "handed_off": 0}
            for _, job in self.jobs():
                result[job["status"]] += 1
            return result

    def cancel(self, job_id):
        if not isinstance(job_id, str) or not JOB_ID.fullmatch(job_id):
            raise MailError("invalid-job")
        with self.lock:
            path = self.spool / (job_id + ".enc")
            if job_id == self.inflight:
                raise MailError("job-in-flight")
            if path.exists():
                path.unlink()
                return True
            return False

    def job_status(self, job_id):
        if not isinstance(job_id, str) or not JOB_ID.fullmatch(job_id):
            raise MailError("invalid-job")
        with self.lock:
            self.purge_expired()
            path = self.spool / (job_id + ".enc")
            if not path.exists():
                return None
            job = self.read(path)
            return {k: job[k] for k in ("id", "kind", "status", "attempts", "error", "created", "expires", "next_attempt")}

    def run_one(self, send: Callable):
        """Single delivery at a time; enqueue/status never wait on SMTP.

        At-least-once delivery: a process crash after SMTP acceptance may
        duplicate a message, so reuse Message-ID and one-use account tokens.
        An in-flight SMTP transaction cannot be recalled.
        """
        if not self.delivery_lock.acquire(blocking=False):
            return False
        try:
            with self.lock:
                self.purge_expired()
                config = self.config()
                if config is None:
                    return False
                _, revision = self.config_record()
                now = int(self.clock())
                candidate = None
                for path, job in self.jobs():
                    if job["status"] in ("queued", "retrying") and job["next_attempt"] <= now:
                        if candidate is None or job["created"] < candidate[1]["created"]:
                            candidate = (path, job)
                if candidate is None:
                    return False
                path, job = candidate
                if job["config_revision"] != revision:
                    job["status"] = "failed"
                    job["error"] = "configuration-changed"
                    for key in ("recipient", "subject", "body"):
                        job.pop(key, None)
                    self.write(path, job)
                    return True
                job["attempts"] += 1
                job["status"] = "retrying" if job["attempts"] < MAX_ATTEMPTS else "failed"
                job["next_attempt"] = now + RETRY[min(job["attempts"] - 1, len(RETRY) - 1)]
                job["error"] = "delivery-interrupted"
                self.write(path, job)
                if job["expires"] <= self.clock():
                    path.unlink()
                    return True
                self.inflight = job["id"]
            # SMTP network IO must never hold the state lock.
            try:
                send(config, job)
            except DeliveryError as err:
                job["error"] = err.category
                if not err.retryable or job["attempts"] >= MAX_ATTEMPTS:
                    job["status"] = "failed"
            else:
                job["status"] = "handed_off" if self.mode == 1 else "accepted"
                job["error"] = None
            with self.lock:
                if job["expires"] <= self.clock():
                    path.unlink()
                else:
                    if job["status"] in ("accepted", "handed_off", "failed"):
                        for key in ("recipient", "subject", "body"):
                            job.pop(key, None)
                    self.write(path, job)
            return True
        finally:
            with self.lock:
                self.inflight = None
            self.delivery_lock.release()


class DeliveryError(MailError):
    def __init__(self, category, retryable):
        super().__init__(category)
        self.category = category
        self.retryable = retryable


def build_message(config, job):
    message = EmailMessage(policy=email.policy.SMTP)
    message["From"] = email.utils.formataddr((config.from_name, config.from_address))
    message["To"] = job["recipient"]
    message["Subject"] = job["subject"]
    message["Date"] = formatdate(job["created"], localtime=False, usegmt=True)
    message["Message-ID"] = job["message_id"]
    message.set_content(job["body"])
    return message


def deliver(config, job, *, context=None, timeout=10):
    """Strict TLS only. SMTP acceptance is not evidence of inbox delivery."""
    ctx = context if context is not None else ssl.create_default_context()
    if not ctx.check_hostname or ctx.verify_mode != ssl.CERT_REQUIRED:
        raise DeliveryError("unsafe-tls-context", False)
    message = build_message(config, job)
    try:
        if config.security == "tls":
            connection = smtplib.SMTP_SSL(config.host, config.port, timeout=timeout, context=ctx)
        else:
            connection = smtplib.SMTP(config.host, config.port, timeout=timeout)
        try:
            connection.ehlo_or_helo_if_needed()
            if config.security == "starttls":
                connection.starttls(context=ctx)
                connection.ehlo()
            if config.username:
                connection.login(config.username, config.password)
            connection.send_message(message, from_addr=config.from_address, to_addrs=[job["recipient"]])
        finally:
            # Close immediately. A failure during QUIT after DATA acceptance
            # must not turn a successfully accepted message into a retry.
            connection.close()
    except ssl.SSLCertVerificationError:
        raise DeliveryError("tls-certificate", False) from None
    except ssl.SSLError:
        raise DeliveryError("tls-failure", False) from None
    except smtplib.SMTPAuthenticationError:
        raise DeliveryError("smtp-authentication", False) from None
    except smtplib.SMTPNotSupportedError:
        raise DeliveryError("smtp-required-feature", False) from None
    except smtplib.SMTPRecipientsRefused as err:
        codes = [item[0] for item in err.recipients.values()]
        raise DeliveryError("smtp-recipient-refused", bool(codes) and all(400 <= c < 500 for c in codes)) from None
    except smtplib.SMTPResponseException as err:
        raise DeliveryError("smtp-rejected", 400 <= err.smtp_code < 500) from None
    except (OSError, smtplib.SMTPException):
        raise DeliveryError("smtp-unavailable", True) from None
