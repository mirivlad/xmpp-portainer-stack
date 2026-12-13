#!/bin/sh
set -eu
mode="${ALLOW_EMAIL_NOTIFY:-0}"
case "$mode" in
  0|2) exec su-exec 10001:10001 python3 /app/worker.py ;;
  1) ;;
  *) echo "Invalid ALLOW_EMAIL_NOTIFY" >&2; exit 2 ;;
esac
# A fixed, installation-specific EHLO avoids arbitrary root configuration
# generated from an HTTP request. No inbound SMTP service is enabled.
domain="${XMPP_DOMAIN:?Set XMPP_DOMAIN}"
case "$domain" in ""|*[!a-zA-Z0-9.-]*|.*|*.) exit 2;; esac
postconf -e "myhostname=mail.$domain" \
  'inet_interfaces=loopback-only' 'inet_protocols=ipv4' \
  'mydestination=' 'relay_domains=' 'relayhost=' \
  'mynetworks=127.0.0.0/8' 'smtp_helo_name=$myhostname' \
  'smtp_tls_security_level=encrypt' \
  'smtp_tls_CAfile=/etc/ssl/certs/ca-certificates.crt' \
  'authorized_submit_users=xmppmail' 'local_transport=error:local delivery disabled' \
  'maximal_queue_lifetime=5m' 'bounce_queue_lifetime=0' \
  'minimal_backoff_time=60s' 'maximal_backoff_time=120s' \
  'queue_run_delay=60s' 'smtp_connect_timeout=10s' \
  'smtp_helo_timeout=15s' 'smtp_data_done_timeout=30s' \
  'smtp_data_init_timeout=15s' 'smtp_data_xfer_timeout=30s' \
  'smtp_mail_timeout=15s' 'smtp_rcpt_timeout=15s' \
  'maillog_file='
postconf -MX smtp/inet
# Do not replay old handoffs on restart; source queue and account tokens
# have their own lifetime. Postfix's short-lived queue is not the durable
# encrypted worker spool.
postfix check >/dev/null 2>&1
postsuper -d ALL >/dev/null 2>&1
postfix start >/dev/null 2>&1
su-exec 10001:10001 python3 /app/worker.py &
worker=$!
trap 'kill -TERM "$worker" 2>/dev/null || true' TERM INT
set +e
while kill -0 "$worker" 2>/dev/null; do
  if ! postfix status >/dev/null 2>&1; then
    kill -TERM "$worker" 2>/dev/null
    wait "$worker"
    exit 1
  fi
  sleep 2 &
  wait $!
done
wait "$worker"
rc=$?
postfix stop >/dev/null 2>&1
exit "$rc"
