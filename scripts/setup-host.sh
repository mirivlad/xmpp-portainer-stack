#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
LEGACY_COMPOSE="${ROOT_DIR}/deploy/host-nginx/docker-compose.yml"
if [[ "${COMPOSE_FILE:-}" != "${LEGACY_COMPOSE}" ]]; then
  echo "Legacy Nginx script only. Set: export COMPOSE_FILE=${LEGACY_COMPOSE}" >&2
  exit 1
fi
ENV_FILE="${1:-${ROOT_DIR}/.env}"

if [[ ${EUID} -ne 0 ]]; then
  echo "Run this script as root, for example: sudo ./scripts/setup-host.sh" >&2
  exit 1
fi

if [[ ! -r "${ENV_FILE}" ]]; then
  echo "Cannot read ${ENV_FILE}. Run ./scripts/init-config.sh or copy .env.example to .env first." >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

XMPP_ADMIN_USER="${XMPP_ADMIN_USER:-admin}"
ADMIN_HTTP_USER="${ADMIN_HTTP_USER:-admin}"
ADMIN_HTPASSWD_FILE="${ADMIN_HTPASSWD_FILE:-/etc/nginx/.htpasswd-xmpp-admin}"
TURN_SECRET_FILE="${TURN_SECRET_FILE:-/var/lib/xmpp-portainer-stack/turn-secret}"
TURN_CONFIG_FILE="${TURN_CONFIG_FILE:-/var/lib/xmpp-portainer-stack/turnserver.conf}"
REGISTER_TEMPLATES_DIR="${REGISTER_TEMPLATES_DIR:-/var/lib/xmpp-portainer-stack/register-templates}"
LANDING_DIR="${LANDING_DIR:-/var/www/xmpp-portainer-stack}"

required_vars=(
  XMPP_DOMAIN
  XMPP_ADMIN_PASSWORD
  ADMIN_HTTP_PASSWORD
  POSTGRES_PASSWORD
  LE_CERT_NAME
  LE_EMAIL
  TURN_SECRET
  TURN_LISTEN_IP
  TURN_RELAY_IP
  TURN_EXTERNAL_IP
)

for var in "${required_vars[@]}"; do
  if [[ -z "${!var:-}" || "${!var}" == "CHANGE_ME" ]]; then
    echo "Set ${var} in ${ENV_FILE}" >&2
    exit 1
  fi
done

if [[ ! "${XMPP_DOMAIN}" =~ ^[A-Za-z0-9.-]+$ ]]; then
  echo "XMPP_DOMAIN contains unsupported characters: ${XMPP_DOMAIN}" >&2
  exit 1
fi

for user_var in XMPP_ADMIN_USER ADMIN_HTTP_USER; do
  if [[ ! "${!user_var}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "${user_var} contains unsupported characters: ${!user_var}" >&2
    exit 1
  fi
done

if [[ ! "${LE_CERT_NAME}" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "LE_CERT_NAME contains unsupported characters: ${LE_CERT_NAME}" >&2
  exit 1
fi

for path_var in ADMIN_HTPASSWD_FILE TURN_SECRET_FILE TURN_CONFIG_FILE REGISTER_TEMPLATES_DIR LANDING_DIR; do
  if [[ ! "${!path_var}" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
    echo "${path_var} must be a simple absolute path: ${!path_var}" >&2
    exit 1
  fi
done

TURN_MIN_PORT="${TURN_MIN_PORT:-49160}"
TURN_MAX_PORT="${TURN_MAX_PORT:-49200}"
CERT_SOURCE_DIR="${CERT_SOURCE_DIR:-/var/lib/xmpp-portainer-stack/certs}"
ACME_WEBROOT="${ACME_WEBROOT:-/var/www/xmpp-acme}"
NGINX_CONF="${NGINX_CONF:-/etc/nginx/conf.d/xmpp-portainer-stack.conf}"

if ! [[ "${TURN_MIN_PORT}" =~ ^[0-9]+$ && "${TURN_MAX_PORT}" =~ ^[0-9]+$ ]]; then
  echo "TURN_MIN_PORT and TURN_MAX_PORT must be numeric." >&2
  exit 1
fi

if (( TURN_MIN_PORT < 1024 || TURN_MAX_PORT > 65535 || TURN_MIN_PORT > TURN_MAX_PORT )); then
  echo "Invalid TURN relay range: ${TURN_MIN_PORT}-${TURN_MAX_PORT}" >&2
  exit 1
fi

for cmd in nginx certbot openssl install sed htpasswd; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Required command not found: ${cmd}" >&2
    if [[ "${cmd}" == "htpasswd" ]]; then
      echo "On Debian/Ubuntu install it with: apt install apache2-utils" >&2
    fi
    exit 1
  fi
done

if [[ -e "${NGINX_CONF}" ]] && ! grep -q '^# Managed by xmpp-portainer-stack' "${NGINX_CONF}"; then
  echo "Refusing to overwrite unmanaged nginx config: ${NGINX_CONF}" >&2
  echo "Move it away, merge nginx/xmpp.conf.template manually, or set NGINX_CONF to another path." >&2
  exit 1
fi

mkdir -p "${ACME_WEBROOT}/.well-known/acme-challenge"
chmod 0755 "${ACME_WEBROOT}" "${ACME_WEBROOT}/.well-known" "${ACME_WEBROOT}/.well-known/acme-challenge"
mkdir -p "$(dirname -- "${NGINX_CONF}")"

render_template() {
  local src="$1"
  local dst="$2"

  sed \
    -e "s|__XMPP_DOMAIN__|${XMPP_DOMAIN}|g" \
    -e "s|__LE_CERT_NAME__|${LE_CERT_NAME}|g" \
    -e "s|__ACME_WEBROOT__|${ACME_WEBROOT}|g" \
    -e "s|__LANDING_DIR__|${LANDING_DIR}|g" \
    -e "s|__ADMIN_HTPASSWD_FILE__|${ADMIN_HTPASSWD_FILE}|g" \
    "${src}" > "${dst}"
}

reload_nginx() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet nginx; then
      systemctl reload nginx
    else
      systemctl start nginx
    fi
  else
    if [[ -r /run/nginx.pid ]]; then
      nginx -s reload
    else
      nginx
    fi
  fi
}

install_nginx_config() {
  local rendered="$1"
  local backup=""

  if [[ -e "${NGINX_CONF}" ]]; then
    backup="$(mktemp)"
    cp -a "${NGINX_CONF}" "${backup}"
  fi

  install -m 0644 -T "${rendered}" "${NGINX_CONF}"

  if ! nginx -t; then
    echo "nginx configuration test failed; restoring previous configuration." >&2
    if [[ -n "${backup}" ]]; then
      cp -a "${backup}" "${NGINX_CONF}"
      rm -f "${backup}"
    else
      rm -f "${NGINX_CONF}"
    fi
    nginx -t || true
    exit 1
  fi

  if [[ -n "${backup}" ]]; then
    rm -f "${backup}"
  fi
  reload_nginx
}

install_admin_htpasswd() {
  local nginx_worker_user=""
  local nginx_worker_group="root"
  local file_mode="0644"
  local tmp_htpasswd

  if [[ -r /etc/nginx/nginx.conf ]]; then
    nginx_worker_user="$(awk '$1 == "user" { gsub(/;/, "", $2); print $2; exit }' /etc/nginx/nginx.conf || true)"
  fi

  if [[ -n "${nginx_worker_user}" ]] && id "${nginx_worker_user}" >/dev/null 2>&1; then
    nginx_worker_group="$(id -gn "${nginx_worker_user}")"
    file_mode="0640"
  fi

  mkdir -p "$(dirname -- "${ADMIN_HTPASSWD_FILE}")"
  tmp_htpasswd="$(mktemp)"
  if ! printf '%s\n' "${ADMIN_HTTP_PASSWORD}" | htpasswd -c -B -i "${tmp_htpasswd}" "${ADMIN_HTTP_USER}" >/dev/null 2>&1; then
    rm -f "${tmp_htpasswd}"
    echo "Failed to generate nginx htpasswd file." >&2
    exit 1
  fi

  install -o root -g "${nginx_worker_group}" -m "${file_mode}" -T "${tmp_htpasswd}" "${ADMIN_HTPASSWD_FILE}"
  rm -f "${tmp_htpasswd}"
}

install_turn_files() {
  local tmp_secret
  local tmp_config

  install -d -m 0700 "$(dirname -- "${TURN_SECRET_FILE}")"
  install -d -m 0700 "$(dirname -- "${TURN_CONFIG_FILE}")"

  tmp_secret="$(mktemp)"
  printf '%s\n' "${TURN_SECRET}" > "${tmp_secret}"
  install -o root -g root -m 0600 -T "${tmp_secret}" "${TURN_SECRET_FILE}"
  rm -f "${tmp_secret}"

  tmp_config="$(mktemp)"
  cat > "${tmp_config}" <<EOF
log-file=stdout
listening-ip=${TURN_LISTEN_IP}
relay-ip=${TURN_RELAY_IP}
external-ip=${TURN_EXTERNAL_IP}/${TURN_RELAY_IP}
fingerprint
use-auth-secret
static-auth-secret=${TURN_SECRET}
realm=turn.${XMPP_DOMAIN}
listening-port=3478
min-port=${TURN_MIN_PORT}
max-port=${TURN_MAX_PORT}
no-multicast-peers
no-cli
no-tls
no-dtls
EOF
  install -o root -g root -m 0600 -T "${tmp_config}" "${TURN_CONFIG_FILE}"
  rm -f "${tmp_config}"
}

install_web_assets() {
  install -d -m 0755 "${REGISTER_TEMPLATES_DIR}" "${LANDING_DIR}"
  local template
  for template in register success simplecaptcha hcaptcha recaptcha; do
    install -m 0644 "${ROOT_DIR}/register-templates/${template}.html" "${REGISTER_TEMPLATES_DIR}/${template}.html"
  done
  local tmp_home
  tmp_home="$(mktemp)"
  sed -e "s|__XMPP_DOMAIN__|${XMPP_DOMAIN}|g" -e "s|__STACK_RELEASE__|$(cat "${ROOT_DIR}/VERSION")|g" "${ROOT_DIR}/web/index.html.template" > "${tmp_home}"
  install -m 0644 -T "${tmp_home}" "${LANDING_DIR}/index.html"
  rm -f "${tmp_home}"
  install -m 0644 "${ROOT_DIR}/web/robots.txt" "${LANDING_DIR}/robots.txt"
  install -m 0644 "${ROOT_DIR}/web/favicon.svg" "${LANDING_DIR}/favicon.svg"
  install -m 0644 "${ROOT_DIR}/web/favicon.ico" "${LANDING_DIR}/favicon.ico"
  for asset in theme.css theme.js landing.css; do
    install -m 0644 "${ROOT_DIR}/web/${asset}" "${LANDING_DIR}/${asset}"
  done
}

CERT_DIR="/etc/letsencrypt/live/${LE_CERT_NAME}"
CERT_FILE="${CERT_DIR}/fullchain.pem"
KEY_FILE="${CERT_DIR}/privkey.pem"

cert_has_required_names() {
  [[ -r "${CERT_FILE}" && -r "${KEY_FILE}" ]] || return 1

  local sans
  sans="$(openssl x509 -in "${CERT_FILE}" -noout -ext subjectAltName 2>/dev/null || true)"

  for name in \
    "${XMPP_DOMAIN}" \
    "conference.${XMPP_DOMAIN}" \
    "share.${XMPP_DOMAIN}"; do
    grep -Fq "DNS:${name}" <<<"${sans}" || return 1
  done
}

cert_is_fresh() {
  [[ -r "${CERT_FILE}" && -r "${KEY_FILE}" ]] || return 1
  openssl x509 -in "${CERT_FILE}" -noout -checkend 86400 >/dev/null 2>&1
}

TMP_HTTP="$(mktemp)"
TMP_FINAL="$(mktemp)"
trap 'rm -f "${TMP_HTTP:-}" "${TMP_FINAL:-}"' EXIT

if cert_has_required_names && cert_is_fresh; then
  echo "Existing certificate ${LE_CERT_NAME} covers all required names and is valid."
else
  echo "Installing temporary HTTP nginx configuration for ACME..."
  render_template "${ROOT_DIR}/nginx/xmpp-http.conf.template" "${TMP_HTTP}"
  install_nginx_config "${TMP_HTTP}"

  certbot_args=(
    certonly
    --webroot
    --webroot-path "${ACME_WEBROOT}"
    --cert-name "${LE_CERT_NAME}"
    --domain "${XMPP_DOMAIN}"
    --domain "conference.${XMPP_DOMAIN}"
    --domain "share.${XMPP_DOMAIN}"
    --email "${LE_EMAIL}"
    --agree-tos
    --non-interactive
  )

  if [[ -r "${CERT_FILE}" ]]; then
    if cert_has_required_names; then
      certbot_args+=(--force-renewal)
    else
      certbot_args+=(--expand)
    fi
  fi

  echo "Requesting/updating Let's Encrypt certificate ${LE_CERT_NAME}..."
  certbot "${certbot_args[@]}"

  if ! cert_has_required_names || ! cert_is_fresh; then
    echo "The resulting certificate is missing a required SAN or is not currently valid." >&2
    exit 1
  fi
fi

echo "Generating HTTP Basic Auth credentials for /admin..."
install_admin_htpasswd

echo "Staging coturn configuration and TURN secret..."
install_turn_files

echo "Installing versioned landing page and registration templates..."
install_web_assets

echo "Installing full nginx reverse proxy configuration..."
render_template "${ROOT_DIR}/nginx/xmpp.conf.template" "${TMP_FINAL}"
install_nginx_config "${TMP_FINAL}"

export CERT_SOURCE_DIR TURN_MIN_PORT TURN_MAX_PORT
bash "${ROOT_DIR}/scripts/sync-certs.sh" "${ENV_FILE}"

HOOK_DIR="/etc/letsencrypt/renewal-hooks/deploy"
HOOK_FILE="${HOOK_DIR}/xmpp-portainer-stack.sh"
mkdir -p "${HOOK_DIR}"

{
  echo '#!/usr/bin/env bash'
  # The variables below must be expanded by the future certbot hook, not here.
  # shellcheck disable=SC2016
  printf 'if [[ -n "${RENEWED_LINEAGE:-}" && "${RENEWED_LINEAGE}" != %q ]]; then exit 0; fi\n' "${CERT_DIR}"
  printf 'exec bash %q %q\n' "${ROOT_DIR}/scripts/sync-certs.sh" "${ENV_FILE}"
} > "${HOOK_FILE}"
chmod 0755 "${HOOK_FILE}"

echo
echo "Host preparation complete."
echo "nginx config:      ${NGINX_CONF}"
echo "admin Basic Auth:  ${ADMIN_HTTP_USER} (${ADMIN_HTPASSWD_FILE})"
echo "certificate:       ${CERT_DIR}"
echo "Prosody cert copy: ${CERT_SOURCE_DIR}"
echo "TURN secret file:  ${TURN_SECRET_FILE}"
echo "coturn config:      ${TURN_CONFIG_FILE}"
echo "registration HTML: ${REGISTER_TEMPLATES_DIR}"
echo "landing HTML:      ${LANDING_DIR}"
echo "certbot hook:      ${HOOK_FILE}"
echo
echo "Next: deploy docker-compose.yml in Portainer or run:"
echo "  cd ${ROOT_DIR} && docker compose up -d --pull always"
echo
echo "After the stack starts, run:"
echo "  sudo ./scripts/doctor.sh"
