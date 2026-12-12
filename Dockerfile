# OmniPrime — VixSrc resolver (Render, Docker runtime)
# Python + curl_cffi + usque (WARP su MASQUE/QUIC:443).
# Niente Chromium/FlareSolverr -> niente OOM su 512 MB.
#
# Nota: Cloudflare ha iniziato a non rispondere agli handshake WireGuard
# (vecchio wireproxy su UDP 2408); MASQUE su QUIC/443 funziona dove
# WireGuard viene bloccato. Per questo si usa usque.
FROM python:3.12-slim

WORKDIR /app
ENV PYTHONUNBUFFERED=1

ARG USQUE_VERSION=4.2.1
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) usque_arch="amd64" ;; \
        arm64) usque_arch="arm64" ;; \
        *) echo "Architettura non supportata: $arch" >&2; exit 1 ;; \
    esac; \
    apt-get update && apt-get install -y --no-install-recommends \
        curl ca-certificates netcat-openbsd unzip \
    && rm -rf /var/lib/apt/lists/*; \
    curl -fL "https://github.com/Diniboy1123/usque/releases/download/v${USQUE_VERSION}/usque_${USQUE_VERSION}_linux_${usque_arch}.zip" \
        -o /tmp/usque.zip; \
    unzip -o /tmp/usque.zip usque -d /usr/local/bin; \
    chmod +x /usr/local/bin/usque; \
    rm -f /tmp/usque.zip

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py entrypoint.sh ./
RUN chmod +x entrypoint.sh

EXPOSE 10000
ENTRYPOINT ["/bin/bash", "/app/entrypoint.sh"]
