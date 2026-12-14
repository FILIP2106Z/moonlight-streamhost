#!/usr/bin/env bash
# Parowanie klienta Moonlight PIN-em przez lokalne API Sunshine.
# Użycie: ./pair-client.sh <PIN> [nazwa-klienta]
#
# Hasło web UI leży w katalogu domowym użytkownika Sunshine: /root (Xorg)
# albo /home/streamhost (Wayland). Można też podać SUNSHINE_PASS_FILE.
set -euo pipefail

PIN="${1:?podaj 4-cyfrowy PIN z Moonlight}"
NAME="${2:-klient}"
USER_NAME="${SUNSHINE_USER:-admin}"
API="${SUNSHINE_WEBUI:-https://127.0.0.1:47990}"

PASS_FILE="${SUNSHINE_PASS_FILE:-}"
if [ -z "$PASS_FILE" ]; then
  for f in /home/streamhost/.sunshine_webui_pass /root/.sunshine_webui_pass; do
    [ -r "$f" ] && { PASS_FILE="$f"; break; }
  done
fi
[ -n "$PASS_FILE" ] && [ -r "$PASS_FILE" ] \
  || { echo "brak hasła web UI (szukałem /home/streamhost i /root); ustaw SUNSHINE_PASS_FILE"; exit 1; }

code=$(curl -sk -o /tmp/pair.out -w '%{http_code}' -u "$USER_NAME:$(cat "$PASS_FILE")" \
  -X POST "$API/api/pin" \
  -H 'Content-Type: application/json' -d "{\"pin\":\"$PIN\",\"name\":\"$NAME\"}")

echo "HTTP $code"
[ "$code" = "200" ] && echo "sparowano: $NAME" || { echo "nie udało się:"; cat /tmp/pair.out; exit 1; }
