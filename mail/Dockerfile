FROM alpine:3.22 AS runtime
RUN apk add --no-cache python3 py3-cryptography ca-certificates \
    && addgroup -S -g 10001 xmppmail \
    && adduser -S -D -H -u 10001 -G xmppmail xmppmail \
    && install -d -m 0700 -o xmppmail -g xmppmail /var/lib/xmpp-mail /var/lib/xmpp-mail-keys
WORKDIR /app
COPY core.py worker.py ./
USER 10001:10001
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
ENTRYPOINT ["python3", "/app/worker.py"]

FROM runtime AS test
USER root
RUN apk add --no-cache openssl
COPY tests/ /app/tests/
USER 10001:10001
ENV PYTHONPATH=/app
ENTRYPOINT ["python3", "-m", "unittest", "discover", "-s", "/app/tests", "-v"]

FROM runtime AS production
