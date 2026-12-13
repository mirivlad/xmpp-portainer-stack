#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for mode in standalone proxy external; do
  scheme=""
  acme="email admin@example.org"
  proxy=""
  admin=admin_basic
  if [[ "$mode" != standalone ]]; then
    scheme=http://
    acme=""
    proxy=$'servers {\ntrusted_proxies static 172.30.0.1/32\ntrusted_proxies_strict\n}'
  fi
  if [[ "$mode" == external ]]; then admin=admin_external; fi
  docker run --rm --network none \
    -e ACCOUNT_PROXY_TOKEN=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
    -e XMPP_DOMAIN=xmpp.example.org \
    -e ADMIN_HTTP_USER=admin \
    -e ADMIN_BASIC_HASH=testhash \
    -e "ADMIN_AUTH_SNIPPET=$admin" \
    -e TRUSTED_PROXY_CIDRS=172.30.0.1/32 \
    -e ADMIN_PROXY_TOKEN=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
    -e "SITE_SCHEME=$scheme" -e "ACME_OPTIONS=$acme" -e "PROXY_OPTIONS=$proxy" \
    -v "$PWD/deploy/Caddyfile:/etc/caddy/Caddyfile:ro" \
    caddy:2.10-alpine caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
  echo "Caddy configuration ($mode): OK"
done
