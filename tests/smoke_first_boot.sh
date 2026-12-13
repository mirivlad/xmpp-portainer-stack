#!/usr/bin/env bash
# Isolated first-boot test with synthetic TLS fixtures. Never opens public ports.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-standalone}"
case "$mode" in standalone|proxy) ;; *) echo "Invalid test mode" >&2; exit 1;; esac
project="xmpp-ci-${GITHUB_RUN_ID:-local}-$mode"
export XMPP_DOMAIN=xmpp.example.org ACME_EMAIL=admin@example.org
export XMPP_ADMIN_USER=admin ADMIN_HTTP_USER=admin XMPP_ADMIN_PASSWORD=ci-only
export ALLOW_EMAIL_NOTIFY="${ALLOW_EMAIL_NOTIFY:-0}"
export BEHIND_REVERSE_PROXY=false
export POSTGRES_PASSWORD=ci-existing-postgres-password TURN_SECRET=ci-existing-turn-secret
if [[ "$mode" == proxy ]]; then export BEHIND_REVERSE_PROXY=true; fi
test_container="${project}-prosody"
caddy_container="${project}-caddy-test"
tls_container="${project}-tls-test"
mail_container="${project}-mail-test"
smtp_container="${project}-smtp-test"
certdir="$(mktemp -d)"
cleanup() {
  docker rm -f "$tls_container" "$mail_container" "$smtp_container" >/dev/null 2>&1 || true
  docker rm -f "$caddy_container" >/dev/null 2>&1 || true
  docker rm -f "$test_container" >/dev/null 2>&1 || true
  docker compose -p "$project" down -v --remove-orphans >/dev/null 2>&1 || true
  docker volume rm "${project}_caddy_data" >/dev/null 2>&1 || true
  rm -rf "$certdir"
}
trap cleanup EXIT

# CI builds the image from the exact checkout. No GitHub raw downloads.
: "${XMPP_BOOTSTRAP_IMAGE:?Build Dockerfile.bootstrap and set XMPP_BOOTSTRAP_IMAGE for the test}"
docker compose -p "$project" run --rm --no-deps bootstrap
docker compose -p "$project" run --rm --no-deps bootstrap
if POSTGRES_PASSWORD=ci-different-password docker compose -p "$project" run --rm --no-deps bootstrap; then
  echo "Bootstrap must reject a different existing PostgreSQL secret" >&2
  exit 1
fi
if docker compose -p "$project" run --rm --no-deps -e STACK_RELEASE=0.0.0 bootstrap; then
  echo "Bootstrap must reject an image from a different release" >&2
  exit 1
fi
docker run --rm --network none -v "${project}_web_site:/site:ro" alpine:3.22 sh -ec '
  test -s /site/favicon.svg
  test -s /site/favicon.ico
  grep -Fq "href=\"/favicon.svg\"" /site/index.html
'
docker compose -p "$project" up -d --no-deps db
state=""
for _ in $(seq 1 60); do
  state="$(docker inspect -f '{{.State.Health.Status}}' "${project}-db-1" 2>/dev/null || true)"
  [[ "$state" == healthy ]] && break
  sleep 2
done
[[ "$state" == healthy ]] || { echo "PostgreSQL did not become healthy"; exit 1; }

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$certdir/tls.key" -out "$certdir/tls.crt" \
  -subj "/CN=xmpp.example.org" \
  -addext "subjectAltName=DNS:xmpp.example.org,DNS:conference.xmpp.example.org,DNS:share.xmpp.example.org" \
  >/dev/null 2>&1
docker volume create "${project}_caddy_data" >/dev/null
docker run --rm --network none -v "$certdir:/src:ro" -v "${project}_caddy_data:/data" \
  alpine:3.22 sh -ec '
    for host in xmpp.example.org conference.xmpp.example.org share.xmpp.example.org; do
      dir="/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$host"
      mkdir -p "$dir"
      cp /src/tls.crt "$dir/$host.crt"
      cp /src/tls.key "$dir/$host.key"
    done
  '

if [[ "$mode" == proxy ]]; then
  docker volume create "${project}_external_certs" >/dev/null
  docker run --rm --network none -v "$certdir:/src:ro" -v "${project}_external_certs:/certs" alpine:3.22 sh -ec '
    cp /src/tls.crt /certs/fullchain.pem
    cp /src/tls.key /certs/privkey.pem
  '
fi
docker compose -p "$project" run -d --no-deps --use-aliases --name "$test_container" prosody
health=""
for _ in $(seq 1 100); do
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$test_container" 2>/dev/null || true)"
  [[ "$health" == healthy ]] && break
  [[ "$(docker inspect -f '{{.State.Status}}' "$test_container" 2>/dev/null || true)" == exited ]] && break
  sleep 3
done
if [[ "$health" != healthy ]]; then
  docker logs --tail 100 "$test_container" || true
  echo "Prosody failed first-boot healthcheck" >&2
  exit 1
fi
docker exec "$test_container" sh -ec '
  test -r /stack-assets/prosody/mod_stack_admin.lua
  runuser -u prosody -- test -r /stack-assets/prosody/mod_stack_admin.lua
  test -r /var/lib/prosody/custom_plugins/share/lua/5.4/mod_register_web.lua
  wget -q -O /tmp/registration.html --header="Host: xmpp.example.org" http://127.0.0.1:5280/register/
  grep -Fq "name=\"username\"" /tmp/registration.html
  grep -Fq "name=\"captcha_reply\"" /tmp/registration.html
'
if [[ "$mode" == proxy ]]; then
  if [[ "${XMPP_ACCOUNT_TESTS:-0}" == 1 ]]; then
    # Trust the synthetic edge's isolated network so Prosody sees HTTPS.
    export TRUSTED_PROXY_CIDRS="$(docker network inspect "${project}_default" --format '{{(index .IPAM.Config 0).Subnet}}')"
    if [[ "$ALLOW_EMAIL_NOTIFY" != 0 ]]; then
      : "${XMPP_MAIL_IMAGE:?Set test mail image}"
      mkdir -m 0777 "$certdir/inbox"
      openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$certdir/smtp.key" -out "$certdir/smtp.crt" -subj "/CN=smtp.example.org" -addext "subjectAltName=DNS:smtp.example.org" >/dev/null 2>&1
      chmod 0644 "$certdir/smtp.crt"
      docker compose -p "$project" run -d --no-deps --use-aliases --name "$mail_container" \
        -e SSL_CERT_FILE=/fixture/ca.crt -v "$certdir/smtp.crt:/fixture/ca.crt:ro" mail
      docker run -d --name "$smtp_container" --network "${project}_mail_egress" --network-alias smtp.example.org \
        --user 0:0 -v "$certdir:/fixture" -v "$PWD/mail/tests/smtp_fixture.py:/smtp_fixture.py:ro" \
        --entrypoint python3 "$XMPP_MAIL_IMAGE" /smtp_fixture.py
      for _ in $(seq 1 30); do
        if docker logs "$mail_container" 2>&1 | grep -q 'mail-worker: ready'; then break; fi
        sleep 1
      done
      docker logs "$mail_container" 2>&1 | grep -q 'mail-worker: ready'
      if [[ "$ALLOW_EMAIL_NOTIFY" == 1 ]]; then
        # Fixture-only relay prevents any public delivery, while testing the
        # real Postfix submission, queue and TLS SMTP transport.
        docker exec "$mail_container" postconf -e 'relayhost=[smtp.example.org]:1587'
        docker exec "$mail_container" postfix reload
      fi
    fi
  fi
  docker compose -p "$project" run -d --no-deps --name "$caddy_container" -p 127.0.0.1::80 caddy
  port="$(docker port "$caddy_container" 80/tcp | cut -d: -f2)"
  url="http://127.0.0.1:$port"
  for _ in $(seq 1 30); do
    if curl -fsS -H 'Host: xmpp.example.org' "$url/favicon.svg" -o "$certdir/icon.svg"; then break; fi
    sleep 1
  done
  cmp "$certdir/icon.svg" web/favicon.svg
  curl -fsS -H 'Host: xmpp.example.org' "$url/" -o "$certdir/index.html"
  grep -Fq 'href="/favicon.svg"' "$certdir/index.html"
  grep -Fq 'https://github.com/mirivlad/xmpp-portainer-stack' "$certdir/index.html"
  for asset in theme.css theme.js landing.css; do
    curl -fsS -H 'Host: xmpp.example.org' "$url/$asset" -o "$certdir/$asset"
    cmp "$certdir/$asset" "web/$asset"
  done
  curl -fsS -H 'Host: xmpp.example.org' "$url/register/" -o "$certdir/register.html"
  grep -Fq 'name="username"' "$certdir/register.html"
  test "$(curl -sS -H 'Host: xmpp.example.org' -o /dev/null -w '%{http_code}' "$url/admin/")" = 401
  # The private files must never be readable through the public site root.
  for path in /app.js /strophe.esm.js /admin/app.js /admin/strophe.esm.js /%61dmin/app.js /./admin/app.js //admin/app.js /foo/../admin/app.js; do
    code="$(curl --path-as-is -sS -H 'Host: xmpp.example.org' -o /dev/null -w '%{http_code}' "$url$path")"
    case "$code" in 401|403|404|308|301) ;; *) echo "Unexpected unauthenticated status $code at $path" >&2; exit 1;; esac
  done
  admin_status="$(curl -sS -u "${ADMIN_HTTP_USER:-admin}:$XMPP_ADMIN_PASSWORD" -H 'Host: xmpp.example.org' -o /dev/null -w '%{http_code}' "$url/admin/")"
  case "$admin_status" in 200|301|302|303|307|308) ;; *) echo "Unexpected authenticated admin status $admin_status" >&2; exit 1;; esac
  check_admin_assets() {
    local asset expected actual
    for asset in style.css app.js strophe.esm.js; do
      case "$asset" in *.css) expected=text/css;; *.js) expected=application/javascript;; esac
      actual="$(curl -fsS "$@" -H 'Host: xmpp.example.org' -o /dev/null -w '%{content_type}' "$url/admin/$asset")"
      case "$actual" in "$expected"|"$expected;"*|text/javascript|text/javascript\;*) ;; *) echo "Unexpected MIME for $asset: $actual" >&2; exit 1;; esac
    done
    echo "Admin CSS and JavaScript MIME types: OK"
  }
  check_admin_assets -u "${ADMIN_HTTP_USER:-admin}:$XMPP_ADMIN_PASSWORD"
  # Both BOSH URL forms must support the initial session request.
  for bosh_path in /http-bind /http-bind/; do
    curl -fsS -H 'Host: xmpp.example.org' -H 'Content-Type: text/xml; charset=utf-8' \
      --data '<body xmlns="http://jabber.org/protocol/httpbind" rid="123456789" to="xmpp.example.org" wait="5" hold="1" ver="1.6" xmlns:xmpp="urn:xmpp:xbosh" xmpp:version="1.0"/>' \
      "$url$bosh_path" -o "$certdir/bosh.xml"
    sid="$(python3 -c 'import sys,xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).getroot().attrib["sid"])' "$certdir/bosh.xml")"
    test -n "$sid"
    curl -fsS -H 'Host: xmpp.example.org' -H 'Content-Type: text/xml; charset=utf-8' \
      --data "<body xmlns=\"http://jabber.org/protocol/httpbind\" rid=\"123456790\" sid=\"$sid\" type=\"terminate\"/>" \
      "$url$bosh_path" -o /dev/null
  done
  echo "BOSH session establishment on both URL variants: OK"

  curl -fsS -H 'Host: xmpp.example.org' "$url/.well-known/host-meta.json" -o "$certdir/host-meta.json"
  grep -Fq 'xmpp-websocket' "$certdir/host-meta.json"
  test "$(curl -sS -H 'Host: conference.xmpp.example.org' -o /dev/null -w '%{http_code}' "$url/")" = 404
  docker exec "$test_container" openssl x509 -in /etc/prosody/certs/xmpp.example.org.crt -noout -fingerprint -sha256 > "$certdir/actual"
  openssl x509 -in "$certdir/tls.crt" -noout -fingerprint -sha256 > "$certdir/expected"
  cmp "$certdir/actual" "$certdir/expected"
  echo "External HTTP proxy, favicon, registration, admin authentication, external TLS: OK"

  # Browser tests use an isolated TLS edge and the same Caddy/Prosody routes.
  if [[ "${XMPP_BROWSER_TESTS:-0}" == 1 ]]; then
    cat > "$certdir/Caddyfile" <<EOF
{
    servers {
        protocols h1 h2
    }
}
https://xmpp.example.org {
    tls /fixture/tls.crt /fixture/tls.key
    log {
        format filter {
            wrap json
            fields {
                request>headers delete
                resp_headers delete
                request>uri replace REDACTED
            }
        }
    }
    reverse_proxy $caddy_container:80
}
EOF
    docker run -d --name "$tls_container" --network "${project}_default" \
      -p 127.0.0.1::443 -v "$certdir:/fixture:ro" caddy:2.10-alpine \
      caddy run --config /fixture/Caddyfile --adapter caddyfile
    tls_port="$(docker port "$tls_container" 443/tcp | cut -d: -f2)"
    for _ in $(seq 1 30); do
      if curl --noproxy "*" -kfsS --resolve "xmpp.example.org:$tls_port:127.0.0.1" \
        "https://xmpp.example.org:$tls_port/favicon.svg" -o /dev/null; then break; fi
      sleep 1
    done
    curl --noproxy "*" -kfsS --resolve "xmpp.example.org:$tls_port:127.0.0.1" "https://xmpp.example.org:$tls_port/favicon.svg" -o /dev/null
    if [[ "${XMPP_ACCOUNT_ONLY:-0}" != 1 ]]; then
    XMPP_TEST_URL="https://xmpp.example.org:$tls_port/admin/" node admin/test-browser.mjs || {
      docker logs --tail 60 "$tls_container" >&2
      docker logs --tail 60 "$test_container" >&2
      exit 1
    }
    fi
    if [[ "${XMPP_ACCOUNT_TESTS:-0}" == 1 ]]; then
      XMPP_TEST_URL="https://xmpp.example.org:$tls_port/admin/" XMPP_TEST_INBOX="$certdir/inbox" node admin/test-accounts.mjs || {
        docker logs --tail 60 "$test_container" >&2
        docker logs --tail 15 "$mail_container" >&2 || true
        exit 1
      }
    fi
    docker rm -f "$tls_container" >/dev/null
  fi

  # Preserve an incompatible legacy htpasswd at the edge without opening /admin.
  docker rm -f "$caddy_container" >/dev/null
  gateway="$(docker network inspect "${project}_default" --format '{{(index .IPAM.Config 0).Gateway}}')"
  token=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  ADMIN_AUTH_MODE=external ADMIN_PROXY_TOKEN="$token" TRUSTED_PROXY_CIDRS="$gateway/32" \
    docker compose -p "$project" run -d --no-deps --name "$caddy_container" -p 127.0.0.1::80 caddy
  port="$(docker port "$caddy_container" 80/tcp | cut -d: -f2)"
  url="http://127.0.0.1:$port"
  for _ in $(seq 1 30); do
    if curl -fsS -H 'Host: xmpp.example.org' "$url/favicon.svg" -o "$certdir/icon.svg"; then break; fi
    sleep 1
  done
  test "$(curl -sS -H 'Host: xmpp.example.org' -o /dev/null -w '%{http_code}' "$url/admin/")" = 403
  test "$(curl -sS -H 'Host: xmpp.example.org' -H 'X-XMPP-Admin-Token: invalid' -o /dev/null -w '%{http_code}' "$url/admin/")" = 403
  admin_status="$(curl -sS -H 'Host: xmpp.example.org' -H "X-XMPP-Admin-Token: $token" -o /dev/null -w '%{http_code}' "$url/admin/")"
  case "$admin_status" in 200|301|302|303|307|308) ;; *) echo "Unexpected external admin status $admin_status" >&2; exit 1;; esac
  check_admin_assets -H "X-XMPP-Admin-Token: $token"
  test "$(curl -sS -H 'Host: xmpp.example.org' -o /dev/null -w '%{http_code}' "$url/admin/app.js")" = 403
  test "$(curl -sS -H 'Host: xmpp.example.org' -H "X-XMPP-Admin-Token: $token" -o /dev/null -w '%{http_code}' "$url/admin/nonexistent.js")" = 404
  ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$caddy_container")"
  docker run --rm --network "${project}_default" alpine:3.22 sh -ec '
    if wget -q -O /dev/null --header="Host: xmpp.example.org" --header="X-XMPP-Admin-Token: $1" "http://$2/admin/"; then
      echo "Admin accepted token from an untrusted peer" >&2; exit 1
    fi
  ' sh "$token" "$ip"
  echo "External admin authentication: valid token and trusted peer required."
fi
echo "First-boot Prosody, SQL, synthetic TLS, modules and registration form ($mode): OK"
