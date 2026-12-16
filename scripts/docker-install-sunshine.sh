#!/usr/bin/env bash
# =============================================================================
#  docker-install-sunshine.sh — instaluje Sunshine w obrazie Docker
# =============================================================================
#  Wybiera pakiet .deb z wydania Sunshine (Ubuntu 24.04, potem 22.04) dla
#  architektury obrazu. Opcjonalny argument / SUNSHINE_TAG wymusza wydanie.
#  Używane tylko podczas budowania obrazu (Dockerfile).
# =============================================================================
set -Eeuo pipefail

WANT_TAG="${1:-${SUNSHINE_TAG:-}}"
export WANT_TAG
export DEBIAN_FRONTEND=noninteractive

log() { printf '[docker-sunshine] %s\n' "$*"; }
die() { printf '[docker-sunshine] BŁĄD: %s\n' "$*" >&2; exit 1; }

URL="$(python3 - <<'PY'
import json, os, platform, re, sys, urllib.request

want_tag = os.environ.get("WANT_TAG", "").strip()
machine = platform.machine().lower()
arch = "arm64" if machine in ("aarch64", "arm64") else "amd64"
api = "https://api.github.com/repos/SunshineStream/Sunshine/releases"
url = f"{api}/tags/{want_tag}" if want_tag else f"{api}/latest"
req = urllib.request.Request(
    url,
    headers={"Accept": "application/vnd.github+json", "User-Agent": "streamhost-docker-build"},
)
with urllib.request.urlopen(req, timeout=30) as response:
    data = json.load(response)
assets = [(a.get("name", ""), a.get("browser_download_url", "")) for a in data.get("assets", [])]
patterns = [
    rf"^sunshine_.*\+ubuntu24\.04_{arch}\.deb$",
    rf"^sunshine_.*\+ubuntu22\.04_{arch}\.deb$",
]
for pattern in patterns:
    rx = re.compile(pattern)
    for name, download in assets:
        if rx.search(name) and download:
            print(download)
            sys.exit(0)
sys.exit("nie znaleziono pakietu .deb Sunshine dla Ubuntu 24.04/22.04 " + arch)
PY
)" || die "nie udało się ustalić URL pakietu Sunshine"

log "pobieram $URL"
curl -fsSL --retry 3 --max-time 600 -o /tmp/sunshine.deb "$URL" \
  || die "pobranie Sunshine nie powiodło się"
apt-get update -qq
apt-get install -y -qq /tmp/sunshine.deb \
  || die "instalacja pakietu Sunshine nie powiodła się"
rm -f /tmp/sunshine.deb
rm -rf /var/lib/apt/lists/*
command -v sunshine >/dev/null 2>&1 || die "brak binarki sunshine po instalacji"
log "zainstalowano: $(sunshine --version 2>&1 | head -1 || echo sunshine)"
