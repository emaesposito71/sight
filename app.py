"""
OmniPrime — VixSrc stream resolver (Render + WARP)
===================================================
Risolve un film/serie (TMDB id) nel link diretto al manifest HLS di VixSrc,
senza passare dal player con le pubblicità.

    GET /api/vixsrc/resolve?type=movie&id={tmdbId}
    GET /api/vixsrc/resolve?type=tv&id={tmdbId}&s={stagione}&e={episodio}

Le richieste a vixsrc escono da Cloudflare WARP su MASQUE (SOCKS5 locale su
127.0.0.1:1080, usque avviato da entrypoint.sh) con TLS impersonation Chrome
(curl_cffi): gli IP datacenter di Render sono bloccati da vixsrc, quelli
WARP no.

Risponde: { "url": "<m3u8 firmato>", "expires": <unix>, "domain": "..." }
Il VIDEO non passa da qui: il browser carica l'm3u8 diretto dal CDN vixcloud.
"""

import os
import re
import time
from urllib.parse import parse_qsl, urlencode, urlparse, urlunparse

from curl_cffi import requests as curl_requests
from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware

WARP_SOCKS = "socks5h://127.0.0.1:1080"  # usque/MASQUE (vedi entrypoint.sh)
PROXIES = {"http": WARP_SOCKS, "https": WARP_SOCKS}
UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
)
DOMAINS_URL = "https://raw.githubusercontent.com/realbestia1/domains/refs/heads/main/domains.json"
FALLBACK_DOMAIN = "vixsrc.to"
CACHE_TTL = 240  # secondi: ben dentro la vita del token (~60 minuti)

app = FastAPI(title="omniprime-vixsrc-resolver")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["GET", "OPTIONS"],
    allow_headers=["*"],
)

_cache: dict = {}          # (type,id,s,e) -> (scade_a, payload)
_domain = {"value": FALLBACK_DOMAIN, "at": 0.0}


def get_domain() -> str:
    """Dominio vixsrc corrente (ruota): da domains.json, con fallback."""
    now = time.time()
    if now - _domain["at"] < 3600 and _domain["value"]:
        return _domain["value"]
    try:
        # GitHub raw non è dietro la protezione di vixsrc: via diretta.
        r = curl_requests.get(DOMAINS_URL, timeout=10)
        cfg = r.json()
        d = str(cfg.get("vixsrc", "")).strip().lower()
        d = d.replace("https://", "").replace("http://", "").rstrip("/")
        if d:
            _domain["value"] = d
    except Exception:
        pass
    _domain["at"] = now
    return _domain["value"]


def fetch(url: str, headers: dict):
    """GET via WARP con impersonation Chrome."""
    return curl_requests.get(
        url,
        impersonate="chrome131",
        proxies=PROXIES,
        headers=headers,
        timeout=25,
        allow_redirects=True,
    )


def api_embed_src(domain: str, type_: str, id_: str, s: str, e: str) -> str:
    """Hop 1: API JSON -> URL della pagina embed."""
    path = f"/api/movie/{id_}" if type_ == "movie" else f"/api/tv/{id_}/{s}/{e}"
    r = fetch(
        f"https://{domain}{path}",
        {
            "User-Agent": UA,
            "Accept": "application/json, text/plain, */*",
            "Referer": f"https://{domain}/",
        },
    )
    if r.status_code != 200:
        raise RuntimeError(f"API HTTP {r.status_code}")
    src = (r.json() or {}).get("src", "")
    if not src:
        raise RuntimeError("API senza campo src")
    return src if src.startswith("http") else f"https://{domain}{src}"


def parse_playlist(html: str, domain: str):
    """Hop 2+3: pagina embed -> URL playlist firmato."""
    m = re.search(
        r"window\.masterPlaylist\s*=\s*\{.*?params\s*:\s*\{(?P<params>.*?)\}"
        r"\s*,\s*url\s*:\s*['\"](?P<url>[^'\"]+)['\"]",
        html,
        re.S,
    )
    if not m:
        raise RuntimeError("masterPlaylist non trovato nella pagina embed")
    params, playlist = m.group("params"), m.group("url").replace("\\/", "/")

    def grab(pat: str) -> str:
        x = re.search(pat, params)
        return x.group(1) if x else ""

    token = grab(r"['\"]token['\"]\s*:\s*['\"]([^'\"]+)['\"]")
    expires = grab(r"['\"]expires['\"]\s*:\s*['\"](\d+)['\"]")
    asn = grab(r"['\"]asn['\"]\s*:\s*['\"]([^'\"]*)['\"]")
    if not token or not expires:
        raise RuntimeError("token/expires assenti nel masterPlaylist")

    if playlist.startswith("/"):
        playlist = f"https://{domain}{playlist}"
    u = urlparse(playlist)
    q = parse_qsl(u.query, keep_blank_values=True)
    q += [("token", token), ("expires", expires)]
    if re.search(r"window\.canPlayFHD\s*=\s*true\b", html, re.I):
        q.append(("h", "1"))
    q.append(("lang", "it"))
    if asn:
        q.append(("asn", asn))
    return urlunparse(u._replace(query=urlencode(q))), int(expires)


@app.get("/health")
def health():
    warp = False
    egress_ip = None
    egress_loc = None
    try:
        r = curl_requests.get(
            "https://www.cloudflare.com/cdn-cgi/trace", proxies=PROXIES, timeout=8
        )
        warp = "warp=on" in r.text
        m = re.search(r"^ip=([0-9.]+)", r.text, re.M)
        egress_ip = m.group(1) if m else None
        m = re.search(r"^loc=(\w+)", r.text, re.M)
        egress_loc = m.group(1) if m else None
    except Exception:
        pass
    return {
        "ok": True,
        "warp": warp,
        "egress_ip": egress_ip,
        "egress_loc": egress_loc,
        "service": "omniprime-vixsrc-resolver",
    }


@app.get("/api/vixsrc/resolve")
def resolve(type: str = "movie", id: str = "", s: str = "1", e: str = "1"):
    type = (type or "movie").lower()
    if type not in ("movie", "tv") or not (id or "").isdigit():
        raise HTTPException(400, "parametri 'type'/'id' non validi")

    key = (type, id, s, e)
    now = time.time()
    if key in _cache and now < _cache[key][0]:
        return _cache[key][1]

    domain = get_domain()
    try:
        embed = api_embed_src(domain, type, id, s, e)
        r = fetch(
            embed,
            {
                "User-Agent": UA,
                "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                "Referer": f"https://{domain}/",
            },
        )
        if r.status_code != 200:
            raise RuntimeError(f"embed HTTP {r.status_code}")
        url, expires = parse_playlist(r.text, domain)
    except HTTPException:
        raise
    except Exception as ex:
        raise HTTPException(502, f"risoluzione vixsrc fallita: {ex}")

    data = {"url": url, "expires": expires, "domain": domain}
    _cache[key] = (now + CACHE_TTL, data)
    return data


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=int(os.getenv("PORT", "10000")))
