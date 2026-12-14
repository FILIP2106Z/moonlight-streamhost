#!/usr/bin/env bash
# Parowanie klienta Moonlight PIN-em przez lokalne API Sunshine.
# Użycie: ./pair-client.sh <PIN> [nazwa-klienta]
set -euo pipefail

PIN="${1:?podaj 4-cyfrowy PIN z Moonlight}"
NAME="${2:-klient}"
PASS_FILE=/root/.sunshine_webui_pass
USER_NAME="${SUNSHINE_USER:-admin}"
[ -f "$PASS_FILE" ] || { echo "brak $PASS_FILE (hasło web UI Sunshine)"; exit 1; }

code=$(curl -sk -o /tmp/pair.out -w '%{http_code}' -u "$USER_NAME:$(cat "$PASS_FILE")" \
  -X POST https://127.0.0.1:47990/api/pin \
  -H 'Content-Type: application/json' -d "{\"pin\":\"$PIN\",\"name\":\"$NAME\"}")

echo "HTTP $code"
[ "$code" = "200" ] && echo "sparowano: $NAME" || { echo "nie udało się:"; cat /tmp/pair.out; exit 1; }
