#!/usr/bin/env bash
# Parowanie klienta Moonlight PIN-em przez lokalne API Sunshine.
# Użycie: ./pair-client.sh <PIN> [nazwa-klienta]
#
# Hasło web UI leży w katalogu domowym użytkownika Sunshine: /root (Xorg)
# albo /home/streamhost (Wayland). Można też podać SUNSHINE_PASS_FILE.
# Obsługuje zarówno nowe API Sunshine (GET /api/pin -> pairing_id + POST),
# jak i starsze wydania (POST {pin, name}).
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

command -v python3 >/dev/null 2>&1 \
  || { echo "brak python3 (potrzebny do obsługi API Sunshine)"; exit 1; }

exec python3 - "$PIN" "$NAME" "$USER_NAME" "$PASS_FILE" "$API" <<'PY'
import base64
import json
import ssl
import sys
import urllib.error
import urllib.request

pin, name, user_name, pass_file, api = sys.argv[1:6]
api = api.rstrip("/")
with open(pass_file, encoding="utf-8") as handle:
    password = handle.read().strip()
token = base64.b64encode(f"{user_name}:{password}".encode()).decode("ascii")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ssl._create_unverified_context()), NoRedirect()
)


def call(method, payload=None, timeout=10):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Accept": "application/json", "Authorization": f"Basic {token}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(f"{api}/api/pin", data=data, method=method, headers=headers)
    try:
        with opener.open(request, timeout=timeout) as response:
            return response.status, response.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", errors="replace").strip()


try:
    status, body = call("GET")
    if status == 200:
        try:
            pending = json.loads(body).get("pairings", [])
        except Exception:
            pending = None
        if isinstance(pending, list):
            if not pending:
                print("brak oczekującego klienta Moonlight — najpierw wybierz Add PC w Moonlight", file=sys.stderr)
                raise SystemExit(2)
            pairing = pending[-1]
            chosen_name = (pairing.get("name") or name or "klient")[:128]
            status, body = call(
                "POST",
                {"pairing_id": pairing.get("id", ""), "pin": pin, "name": chosen_name},
                timeout=20,
            )
        else:
            chosen_name = name
            status, body = call("POST", {"pin": pin, "name": name})
    elif status in (404, 405):
        chosen_name = name
        status, body = call("POST", {"pin": pin, "name": name})
    else:
        chosen_name = name
except urllib.error.URLError as exc:
    print(f"błąd połączenia z Sunshine: {exc.reason}", file=sys.stderr)
    raise SystemExit(1)

print(f"HTTP {status}")
if status != 200:
    if body:
        print(body, file=sys.stderr)
    raise SystemExit(1)
try:
    parsed = json.loads(body) if body.strip() else {}
except Exception:
    parsed = {}
if isinstance(parsed, dict) and not parsed.get("status", True):
    print(f"nie udało się: {body}", file=sys.stderr)
    raise SystemExit(1)
print(f"sparowano: {chosen_name}")
PY
