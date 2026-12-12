#!/bin/bash
# Avvia Cloudflare WARP su MASQUE (usque) e poi il resolver.
# usque espone un SOCKS5 su 127.0.0.1:1080: da lì escono le richieste a vixsrc,
# perché gli IP datacenter di Render sono bloccati.
# MASQUE viaggia su QUIC/UDP 443: funziona anche dove Cloudflare non risponde
# più agli handshake WireGuard (vecchio wireproxy su UDP 2408).
set -u

WARP_DIR=/tmp/warp
USQUE_CONF="$WARP_DIR/config.json"
SOCKS_HOST=127.0.0.1
SOCKS_PORT=1080

mkdir -p "$WARP_DIR"

# 1) Config usque: da variabile d'ambiente (base64) oppure registrazione nuova.
if [ -n "${USQUE_CONF_B64:-}" ]; then
  echo "Uso USQUE_CONF_B64 fornita dall'ambiente."
  printf '%s' "$USQUE_CONF_B64" | base64 -d > "$USQUE_CONF" || {
    echo "USQUE_CONF_B64 non valida." >&2; exit 1;
  }
elif [ ! -s "$USQUE_CONF" ]; then
  echo "Nessuna config usque: registrazione nuovo device..."
  if ! /usr/local/bin/usque -c "$USQUE_CONF" register -a -n omniprime; then
    echo "Registrazione usque fallita." >&2; exit 1
  fi
  echo "Config usque salvata."
else
  echo "Riutilizzo config usque esistente."
fi

# 2) Avvio usque in modalità SOCKS5 (MASQUE su QUIC/443, con reconnect).
#    --no-tunnel-ipv6: egress solo IPv4 (i token possono essere legati all'IPv4).
echo "Avvio usque (SOCKS5 su ${SOCKS_HOST}:${SOCKS_PORT})..."
/usr/local/bin/usque -c "$USQUE_CONF" socks \
  -b "$SOCKS_HOST" -p "$SOCKS_PORT" --always-reconnect --no-tunnel-ipv6 \
  >"$WARP_DIR/usque.log" 2>&1 &
UPID=$!

# 3) Attesa che il SOCKS risponda e che WARP sia davvero attivo.
ready=0
for i in $(seq 1 30); do
  if ! kill -0 "$UPID" 2>/dev/null; then
    echo "usque uscito subito. Log:" >&2; cat "$WARP_DIR/usque.log" >&2; exit 1
  fi
  if nc -z "$SOCKS_HOST" "$SOCKS_PORT" 2>/dev/null; then
    trace=$(curl -s --socks5-hostname "${SOCKS_HOST}:${SOCKS_PORT}" \
      --connect-timeout 3 --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    if printf '%s' "$trace" | grep -q '^warp=on'; then
      echo "WARP (MASQUE) attivo (egress: $(printf '%s' "$trace" | grep '^ip=' | cut -d= -f2))."
      ready=1
      break
    fi
  fi
  sleep 1
done
if [ "$ready" != "1" ]; then
  echo "WARP non si è alzato entro 30s. Log usque:" >&2
  cat "$WARP_DIR/usque.log" >&2
  exit 1
fi

# 4) Resolver.
echo "Avvio resolver su porta ${PORT:-10000}..."
cd /app || exit 1
exec python app.py
