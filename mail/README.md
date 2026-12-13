# Mail worker — internal delivery service

This directory implements the delivery-layer and direct-mode DNS/DKIM foundation of the accepted [account and email architecture](../docs/email-architecture.md). It is wired into the versioned Compose and Prosody account module. Do not expose it through Caddy, Nginx or a published Docker port. It is not a standalone public SMTP relay.

- Mode 0 exits successfully; if existing encrypted state is present it invalidates pending jobs.
- Mode 2 runs a private SMTP worker. TLS certificate and hostname verification are compulsory; external SMTP without TLS is not supported.
- Mode 1 starts outbound-only Postfix, DKIM signing and DNS APIs; fixed installation EHLO and IPv4 only.

The private API uses an independent 64-character lowercase hex bearer token read from `MAIL_SERVICE_TOKEN_FILE` (default `/run/mail-service/token`). The caller must enforce account and operator authorization; the token grants access to the worker and must never be exposed to a browser. Runtime uses UID/GID 10001, private mode-0700 directories, no additional database. Bind only on an isolated internal network. Backup the state and key volumes together. No host port publication is needed.

| Endpoint | Contract |
|---|---|
| GET /v1/status | Mode, configured flag, queue counts (not verified inbox readiness) |
| GET /v1/config | Redacted mode-specific settings or null |
| PUT /v1/config | Full replacement: external SMTP fields in mode 2; from_address, from_name, mta_name, outbound_ip, selector in mode 1 |
| GET /v1/dns | Mode 1: generated DNS records and public DKIM key |
| GET /v1/dns/check | Mode 1: read-only DNS comparisons, not complete SPF/DMARC validation |
| POST /v1/jobs | Trusted caller provides kind, recipient, subject, body, expires (Unix seconds); returns job id |
| GET /v1/jobs/:id | Redacted job status and error category |
| DELETE /v1/jobs/:id | Cancel pending job; an in-flight SMTP transaction cannot be recalled |

This is an internal protocol, not an operator API. The Prosody bridge generates fixed security-message templates, check roles, reauthentication, quotas and account state; never pass arbitrary browser-provided mail bodies to the worker. Config replacement currently requires all fields; explicit keep/replace/clear operations are supported.

The encrypted spool is bounded (1000 jobs including short-lived terminal status records), with a maximum of five attempts and delays of 1, 5, 15 and 60 minutes. Jobs expire and are purged; terminal jobs shed recipient, subject and body. SMTP acceptance is not end-to-end delivery. A crash can duplicate an already accepted message; retries use the same Message-ID. One-use account tokens are a separate layer. Config changes prevent queued jobs from being sent through the replacement relay; an already in-flight attempt can finish. Direct-mode jobs have a separate handed_off status for local Postfix acceptance. External acceptance and mailbox receipt remain distinct. Mode transitions invalidate pending worker jobs. Postfix uses a short-lived local queue, cleared at startup. The versioned stack includes the account module and admin UI; the worker API remains private.

## Development tests

```sh
docker build --target test -t xmpp-mail-test:local mail
docker run --rm --network none xmpp-mail-test:local
docker build -t xmpp-mail:local mail
docker run --rm --network none -e ALLOW_EMAIL_NOTIFY=0 xmpp-mail:local
```

Tests use synthetic local SMTP sinks with temporary TLS certificates, no real mail delivery or external accounts. The default container image contains Python and the distribution's maintained cryptography package. The direct-deps stage adds dkimpy and dnspython; the test stage adds OpenSSL CLI. The single production image includes Postfix and DNS/DKIM dependencies; only mode 1 starts Postfix.
