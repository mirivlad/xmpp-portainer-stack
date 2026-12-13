"""Loopback/network-isolated test SMTP sink; never deploy this server."""
import os
import socketserver
import ssl
import sys
import uuid
from pathlib import Path

class Sink(socketserver.StreamRequestHandler):
    def handle(self):
        def reply(s):
            self.wfile.write(s + b"\r\n")
            self.wfile.flush()
        secure = False
        reply(b"220 smtp.example.org test sink")
        while True:
            data = self.rfile.readline(65536)
            if not data:
                return
            cmd = data.split(None, 1)[0].upper()
            if cmd == b"EHLO":
                reply(b"250-smtp.example.org")
                reply(b"250 AUTH PLAIN" if secure else b"250 STARTTLS")
            elif cmd == b"STARTTLS":
                reply(b"220 Ready")
                self.rfile.close(); self.wfile.close()
                self.connection = self.server.context.wrap_socket(self.connection, server_side=True)
                self.rfile = self.connection.makefile("rb")
                self.wfile = self.connection.makefile("wb")
                secure = True
            elif cmd == b"AUTH" and secure:
                reply(b"235 authenticated")
            elif cmd in (b"MAIL", b"RCPT") and secure:
                reply(b"250 OK")
            elif cmd == b"DATA" and secure:
                reply(b"354 go ahead")
                lines = []
                while True:
                    line = self.rfile.readline(65536)
                    if line in (b".\r\n", b""):
                        break
                    lines.append(line[1:] if line.startswith(b"..") else line)
                dest = Path("/fixture/inbox") / (uuid.uuid4().hex + ".eml")
                tmp = dest.with_suffix(".tmp")
                tmp.write_bytes(b"".join(lines))
                os.chmod(tmp, 0o644)
                tmp.rename(dest)
                reply(b"250 accepted")
            elif cmd == b"QUIT":
                reply(b"221 bye")
                return
            else:
                reply(b"500 unsupported")
    def finish(self):
        try:
            super().finish()
        finally:
            self.connection.close()

class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True
    def handle_error(self, *args):
        pass

server = Server(("0.0.0.0", 1587), Sink)
server.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
server.context.load_cert_chain("/fixture/smtp.crt", "/fixture/smtp.key")
server.serve_forever()
