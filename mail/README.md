# Mail worker — development foundation

This directory implements the first delivery-layer slice of the accepted [account and email architecture](../docs/email-architecture.md). It is **not wired into the production Compose or Prosody yet**. Do not expose it through Caddy, Nginx or a published Docker port. It is not a standalone public SMTP relay.

- Mode 0 exits successfully without initializing state or reading a service token.
- Mode 2 runs a private SMTP worker. TLS certificate and hostname verification are compulsory; external SMTP without TLS is not supported.
- Mode 1 deliberately fails closed until the direct Postfix/DKIM transport is implemented.

The private API uses an independent 64-character lowercase hex bearer token read from `MAIL_SERVICE_TOKEN_FILE` (default `/run/mail-service/token`). The caller must enforce account and operator authorization; the token grants access to the worker and must never be exposed to a browser. Runtime uses UID/GID 10001, private mode-0700 directories, no additional database. Bind only on an isolated internal network. Backup the state and key volumes together. No host port publication is needed.

| Endpoint | Contract |
|---|---|
| GET /v1/status | Mode, configured flag, queue counts (not verified inbox readiness) |
| GET /v1/config | Redacted settings or null |
| PUT /v1/config | Full replacement: host, port, security (tls/starttls), username, password, from_address, from_name |
| POST /v1/jobs | Trusted caller provides kind, recipient, subject, body, expires (Unix seconds); returns job id |
| GET /v1/jobs/:id | Redacted job status and error category |
| DELETE /v1/jobs/:id | Cancel pending job; an in-flight SMTP transaction cannot be recalled |

This is an internal protocol, not an operator API. A future Prosody bridge will generate fixed security-message templates, check roles, reauthentication, quotas and account state; never pass arbitrary browser-provided mail bodies to the worker. Config replacement currently requires all fields; keep/clear password semantics belong to the authorized configuration bridge.

The encrypted spool is bounded (1000 jobs including short-lived terminal status records), with a maximum of five attempts and delays of 1, 5, 15 and 60 minutes. Jobs expire and are purged; terminal jobs shed recipient, subject and body. SMTP acceptance is not end-to-end delivery. A crash can duplicate an already accepted message; retries use the same Message-ID. One-use account tokens are a separate layer. Config changes prevent queued jobs from being sent through the replacement relay; an already in-flight attempt can finish. No public registration, reset tokens, direct MTA, DNS wizard, readiness receipt flow or account UI is implemented by this slice.

## Development tests

```sh
docker build --target test -t xmpp-mail-test:local mail
docker run --rm --network none xmpp-mail-test:local
docker build -t xmpp-mail:local mail
docker run --rm --network none -e ALLOW_EMAIL_NOTIFY=0 xmpp-mail:local
```

Tests use synthetic local SMTP sinks with temporary TLS certificates, no real mail delivery or external accounts. The default container image contains Python and the distribution's maintained cryptography package; OpenSSL CLI is only needed in the test stage.
