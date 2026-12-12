# OmniPrime — VixSrc resolver (Render, Docker runtime)
# Python + curl_cffi + wireproxy (WARP userspace). Immagine leggera:
# niente Chromium/FlareSolverr/Tor -> niente OOM su 512 MB.
FROM python:3.12-slim

WORKDIR /app
ENV PYTHONUNBUFFERED=1

# wireproxy (SOCKS5 userspace per WARP) + generatore config WARP.
# Stessi binari pinnati usati da EasyProxy.
ARG WARP_GENERATOR_COMMIT=d4616f154d654d5c159c193432159240c96614bb
ARG WIREPROXY_VERSION=1.1.3
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) wireproxy_arch="amd64" ;; \
        arm64) wireproxy_arch="arm64" ;; \
        *) echo "Architettura non supportata: $arch" >&2; exit 1 ;; \
    esac; \
    apt-get update && apt-get install -y --no-install-recommends \
        curl ca-certificates netcat-openbsd jq wireguard-tools \
    && rm -rf /var/lib/apt/lists/*; \
    curl -fL "https://raw.githubusercontent.com/lanrat/wireguard-warp-generator/${WARP_GENERATOR_COMMIT}/scripts/warp-register.sh" \
        -o /usr/local/bin/warp-register; \
    chmod 700 /usr/local/bin/warp-register; \
    curl -fL "https://github.com/windtf/wireproxy/releases/download/v${WIREPROXY_VERSION}/wireproxy_linux_${wireproxy_arch}.tar.gz" \
        -o /tmp/wireproxy.tar.gz; \
    tar -xzf /tmp/wireproxy.tar.gz -C /usr/local/bin wireproxy; \
    chmod +x /usr/local/bin/wireproxy; \
    rm -f /tmp/wireproxy.tar.gz

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py entrypoint.sh ./
RUN chmod +x entrypoint.sh

EXPOSE 10000
ENTRYPOINT ["/bin/bash", "/app/entrypoint.sh"]
