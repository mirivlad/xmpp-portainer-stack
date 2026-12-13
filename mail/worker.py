"""Private mail worker HTTP boundary. Not a public web application.

Only deploy on an isolated internal network with a generated service token.
Prosody must authorize every action before calling this worker.
"""
from __future__ import annotations

import fcntl
import hmac
import json
import os
import re
import signal
import stat
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import ThreadingMixIn

from core import JOB_ID, MailError, Store, deliver, private_dir

MAX_REQUEST = 128 * 1024
MAX_CLIENTS = 8
API_TOKEN = re.compile(r"[a-f0-9]{64}\Z")
JOB_PATH = re.compile(r"/v1/jobs/([a-f0-9]{32})\Z")


def read_token(path):
    path = Path(path)
    try:
        if path.is_symlink() or not stat.S_ISREG(path.stat().st_mode) or path.stat().st_size not in (64, 65):
            raise MailError("invalid-service-token")
        token = path.read_text().removesuffix("\n")
    except (OSError, UnicodeError):
        raise MailError("invalid-service-token") from None
    if not API_TOKEN.fullmatch(token):
        raise MailError("invalid-service-token")
    return token


class InternalServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    block_on_close = False
    allow_reuse_address = True
    request_queue_size = MAX_CLIENTS

    def __init__(self, address, store, token):
        if not API_TOKEN.fullmatch(token):
            raise MailError("invalid-service-token")
        self.store = store
        self.auth = "Bearer " + token
        self.slots = threading.BoundedSemaphore(MAX_CLIENTS)
        super().__init__(address, Handler)

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(5)
        return sock, addr

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # No request bodies, remote SMTP details or secrets in diagnostics.
        print("mail-api: request-failed", flush=True)


class Handler(BaseHTTPRequestHandler):
    server_version = "XMPP-Mail"
    sys_version = ""
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt, *args):
        pass

    def reply(self, status, data):
        body = json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def body(self):
        lengths = self.headers.get_all("Content-Length", [])
        if len(lengths) != 1 or self.headers.get("Transfer-Encoding"):
            raise MailError("invalid-length")
        if not lengths[0].isascii() or not lengths[0].isdigit() or len(lengths[0]) > 6:
            raise MailError("invalid-length")
        size = int(lengths[0])
        if size > MAX_REQUEST:
            raise MailError("request-too-large")
        if self.headers.get_content_type() != "application/json":
            raise MailError("invalid-content-type")
        try:
            data = self.rfile.read(size)
            if len(data) != size:
                raise MailError("invalid-length")
            value = json.loads(data)
        except (ValueError, UnicodeError, RecursionError):
            raise MailError("invalid-json") from None
        if not isinstance(value, dict):
            raise MailError("invalid-json")
        return value

    def dispatch(self):
        self.close_connection = True
        auth = self.headers.get_all("Authorization", [])
        if len(auth) != 1 or not hmac.compare_digest(auth[0].encode("utf-8"), self.server.auth.encode("ascii")):
            return self.reply(401, {"error": "unauthorized"})
        store = self.server.store
        job_match = JOB_PATH.fullmatch(self.path)
        try:
            if self.command == "GET" and self.path == "/v1/status":
                return self.reply(200, {"mode": store.mode, "configured": store.config() is not None, "queue": store.status()})
            if self.command == "GET" and self.path == "/v1/config":
                config = store.config()
                return self.reply(200, {"config": config.redacted() if config else None})
            if self.command == "PUT" and self.path == "/v1/config":
                return self.reply(200, {"config": store.configure(self.body())})
            if self.command == "GET" and self.path == "/v1/dns":
                if store.mode != 1:
                    return self.reply(409, {"error": "direct-mode-required"})
                from direct import DKIMKeys, dns_records
                with store.lock:
                    config = store.config()
                    if config is None:
                        return self.reply(409, {"error": "smtp-not-configured"})
                    return self.reply(200, {"records": dns_records(config, DKIMKeys(store.keys))})
            if self.command == "GET" and self.path == "/v1/dns/check":
                if store.mode != 1:
                    return self.reply(409, {"error": "direct-mode-required"})
                from direct import DKIMKeys, check_dns
                with store.lock:
                    config = store.config()
                    if config is None:
                        return self.reply(409, {"error": "smtp-not-configured"})
                # DNS IO outside the state lock.
                return self.reply(200, {"checks": check_dns(config, DKIMKeys(store.keys))})
            if self.command == "POST" and self.path == "/v1/jobs":
                data = self.body()
                if set(data) != {"kind", "recipient", "subject", "body", "expires"}:
                    raise MailError("invalid-job")
                return self.reply(202, {"id": store.enqueue(**data)})
            if job_match and self.command == "GET":
                job = store.job_status(job_match[1])
                return self.reply(200, job) if job else self.reply(404, {"error": "not-found"})
            if job_match and self.command == "DELETE":
                return self.reply(200, {"cancelled": store.cancel(job_match[1])})
            return self.reply(404, {"error": "not-found"})
        except MailError as error:
            category = str(error)
            status = 400
            if category == "request-too-large":
                status = 413
            elif category in ("queue-full", "job-in-flight", "smtp-not-configured", "direct-mode-required"):
                status = 409
            elif category in ("unreadable-state", "unsafe-state", "invalid-config-state"):
                status = 503
            return self.reply(status, {"error": category})
        except (TypeError, KeyError, OverflowError):
            return self.reply(400, {"error": "invalid-input"})
        except (OSError, RuntimeError):
            return self.reply(503, {"error": "worker-unavailable"})

    do_GET = do_PUT = do_POST = do_DELETE = dispatch


def work(store, stopping):
    while not stopping.is_set():
        try:
            if not store.run_one(deliver):
                stopping.wait(1)
        except Exception:
            # Do not log exceptions that might contain credentials or message text.
            print("mail-worker: delivery-state-error", flush=True)
            stopping.wait(10)


def main():
    mode = os.environ.get("ALLOW_EMAIL_NOTIFY", "0")
    if mode == "0":
        print("mail-worker: disabled", flush=True)
        return 0
    if mode != "2":
        # Direct MTA mode is deliberately not available in this foundation.
        print("mail-worker: unsupported mode", flush=True)
        return 2
    try:
        token = read_token(os.environ.get("MAIL_SERVICE_TOKEN_FILE", "/run/mail-service/token"))
        state = private_dir(os.environ.get("MAIL_STATE_DIR", "/var/lib/xmpp-mail"))
        keys = private_dir(os.environ.get("MAIL_KEY_DIR", "/var/lib/xmpp-mail-keys"))
        lock = os.open(state / ".worker.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        # One writer process per state directory.
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        store = Store(state, keys)
        server = InternalServer(("0.0.0.0", 8090), store, token)
    except (MailError, OSError, ValueError):
        print("mail-worker: startup-failed", flush=True)
        return 1
    stopping = threading.Event()
    sender = threading.Thread(target=work, args=(store, stopping), daemon=True)
    sender.start()
    def stop(signum, frame):
        stopping.set()
        threading.Thread(target=server.shutdown, daemon=True).start()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    print("mail-worker: ready (external SMTP)", flush=True)
    try:
        server.serve_forever(poll_interval=0.25)
    finally:
        stopping.set()
        server.server_close()
        sender.join(timeout=15)
        # Process lifetime owns the file lock; don't release it while sender
        # could still be writing after the shutdown timeout.
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
