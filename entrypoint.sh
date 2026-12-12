#!/bin/bash
# Avvia Cloudflare WARP (userspace, via wireproxy) e poi il resolver.
# WARP espone un SOCKS5 su 127.0.0.1:1080: da lì escono le richieste a vixsrc,
# perché gli IP datacenter di Render sono bloccati.
set -u

WARP_DIR=/tmp/warp
WARP_CONF="$WARP_DIR/warp.conf"
WIREPROXY_CONF="$WARP_DIR/wireproxy.conf"
SOCKS_HOST=127.0.0.1
SOCKS_PORT=1080

mkdir -p "$WARP_DIR"

# 1) Config WARP: da variabile d'ambiente (base64) oppure registrazione nuova.
if [ -n "${WARP_CONF_B64:-}" ]; then
  echo "Uso WARP_CONF_B64 fornita dall'ambiente."
  printf '%s' "$WARP_CONF_B64" | base64 -d > "$WARP_CONF" || {
    echo "WARP_CONF_B64 non valida." >&2; exit 1;
  }
elif [ ! -s "$WARP_CONF" ]; then
  echo "Nessuna config WARP: registrazione nuovo device..."
  if ! WARP_DNS="1.1.1.1, 1.0.0.1" WARP_MTU="1280" WARP_ALLOWED_IPS="0.0.0.0/0" \
       WARP_PERSISTENT_KEEPALIVE="25" WARP_DEVICE_TYPE="Linux" WARP_LOCALE="en_US" \
       /usr/local/bin/warp-register > "$WARP_CONF.tmp"; then
    echo "Registrazione WARP fallita." >&2; exit 1
  fi
  chmod 600 "$WARP_CONF.tmp"
  mv -f "$WARP_CONF.tmp" "$WARP_CONF"
  echo "Config WARP salvata."
else
  echo "Riutilizzo config WARP esistente."
fi

# 2) Config wireproxy: togli gli indirizzi IPv6 (egress solo IPv4) e aggiungi
#    la sezione SOCKS5.
sed -E '/^(Address|AllowedIPs|DNS) = / { s/, *[^, ]*:[^, ]*//g }' "$WARP_CONF" > "$WIREPROXY_CONF"
printf '\n[Socks5]\nBindAddress = %s:%s\n' "$SOCKS_HOST" "$SOCKS_PORT" >> "$WIREPROXY_CONF"
chmod 600 "$WIREPROXY_CONF"

# 3) Avvio wireproxy.
echo "Avvio wireproxy (SOCKS5 su ${SOCKS_HOST}:${SOCKS_PORT})..."
/usr/local/bin/wireproxy -c "$WIREPROXY_CONF" >"$WARP_DIR/wireproxy.log" 2>&1 &
WPID=$!

# 4) Attesa che il SOCKS risponda e che WARP sia davvero attivo.
ready=0
for i in $(seq 1 30); do
  if ! kill -0 "$WPID" 2>/dev/null; then
    echo "wireproxy uscito subito. Log:" >&2; cat "$WARP_DIR/wireproxy.log" >&2; exit 1
  fi
  if nc -z "$SOCKS_HOST" "$SOCKS_PORT" 2>/dev/null; then
    trace=$(curl -s --socks5-hostname "${SOCKS_HOST}:${SOCKS_PORT}" \
      --connect-timeout 3 --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    if printf '%s' "$trace" | grep -q '^warp=on'; then
      echo "WARP attivo (egress: $(printf '%s' "$trace" | grep '^ip=' | cut -d= -f2))."
      ready=1
      break
    fi
  fi
  sleep 1
done
if [ "$ready" != "1" ]; then
  echo "WARP non si è alzato entro 30s. Log wireproxy:" >&2
  cat "$WARP_DIR/wireproxy.log" >&2
  exit 1
fi

# 5) Resolver.
echo "Avvio resolver su porta ${PORT:-10000}..."
cd /app || exit 1
exec python app.py
