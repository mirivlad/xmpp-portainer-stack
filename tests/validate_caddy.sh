#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for mode in standalone proxy; do
  scheme=""
  acme="email admin@example.org"
  proxy=""
  if [[ "$mode" == proxy ]]; then
    scheme=http://
    acme=""
    proxy=$'servers {\ntrusted_proxies static 172.30.0.1/32\ntrusted_proxies_strict\n}'
  fi
  docker run --rm --network none \
    -e XMPP_DOMAIN=xmpp.example.org \
    -e ADMIN_HTTP_USER=admin \
    -e ADMIN_BASIC_HASH=testhash \
    -e "SITE_SCHEME=$scheme" -e "ACME_OPTIONS=$acme" -e "PROXY_OPTIONS=$proxy" \
    -v "$PWD/deploy/Caddyfile:/etc/caddy/Caddyfile:ro" \
    caddy:2.10-alpine caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
  echo "Caddy configuration ($mode): OK"
done
