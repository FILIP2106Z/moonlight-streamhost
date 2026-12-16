#!/usr/bin/env bash
# =============================================================================
#  docker-entrypoint.sh — start obrazu moonlight-streamhost (tryb Docker)
# =============================================================================
#  Domyślnie (`serve`):
#    1. przygotowuje katalogi i konfigurację Sunshine (capture=x11),
#    2. startuje Xvfb :99 + audio PipeWire + openbox + Sunshine,
#    3. tworzy konto Web UI Sunshine (jeśli brak),
#    4. uruchamia tailscaled (jeśli jest /dev/net/tun),
#    5. odtwarza launchery zainstalowanych aplikacji (wolumen /home/streamhost),
#    6. opcjonalnie łączy Tailscale, gdy ustawiono TS_AUTHKEY,
#    7. oddaje główny proces panelowi WWW na porcie 8080.
#
#  Inne polecenie (np. `docker run ... bash`) jest wykonywane wprost.
# =============================================================================
set -Eeuo pipefail

log() { printf '[streamhost] %s\n' "$*"; }

if [ "${1:-serve}" != "serve" ]; then
  exec "$@"
fi

SH_USER="${STREAMHOST_USER:-streamhost}"
SH_HOME="${STREAMHOST_USER_HOME:-/home/streamhost}"
RUNDIR="${STREAMHOST_RUN_DIR:-/run/streamhost}"
STATE_DIR="${STREAMHOST_STATE_DIR:-/var/lib/streamhost}"
DISPLAY_NUM="${STREAMHOST_DISPLAY:-:99}"

# --- mirror logów kontenera do wolumenu (podgląd "docker logs" w panelu) -----
mkdir -p "$STATE_DIR"
CONTAINER_LOG="${STREAMHOST_CONTAINER_LOG:-$STATE_DIR/container.log}"
if [ -f "$CONTAINER_LOG" ]; then
  LOG_SIZE="$(wc -c <"$CONTAINER_LOG" 2>/dev/null || echo 0)"
  if [ "${LOG_SIZE:-0}" -gt 2097152 ]; then
    tail -c 262144 "$CONTAINER_LOG" >"$CONTAINER_LOG.tmp" 2>/dev/null \
      && mv "$CONTAINER_LOG.tmp" "$CONTAINER_LOG" || rm -f "$CONTAINER_LOG.tmp"
  fi
fi
exec > >(tee -a "$CONTAINER_LOG") 2>&1
log "--- start kontenera $(date -Is 2>/dev/null || date) ---"

# --- użytkownik sesji i katalogi (również na świeżym wolumenie) -------------
if ! id "$SH_USER" >/dev/null 2>&1; then
  useradd -r -m -d "$SH_HOME" -s /bin/bash "$SH_USER"
fi
for grp in video render input audio; do
  getent group "$grp" >/dev/null 2>&1 || groupadd -f "$grp" 2>/dev/null || true
  usermod -aG "$grp" "$SH_USER" 2>/dev/null || true
done

mkdir -p "$SH_HOME" "$RUNDIR" "$STATE_DIR" /tmp/.X11-unix /var/log /var/lib/tailscale /run/tailscale
chmod 1777 /tmp/.X11-unix 2>/dev/null || true
chown "$SH_USER:$SH_USER" "$SH_HOME" "$RUNDIR" 2>/dev/null || true
chmod 700 "$RUNDIR" 2>/dev/null || true

# --- konfiguracja Sunshine + launchery --------------------------------------
if [ -x /usr/local/bin/streamhost-setup.sh ]; then
  /usr/local/bin/streamhost-setup.sh config || log "uwaga: konfiguracja Sunshine zgłosiła problem"
fi

# --- konto Web UI Sunshine PRZED startem (Sunshine czyta stan tylko raz) -----
if [ -x /usr/local/bin/streamhost-setup.sh ]; then
  /usr/local/bin/streamhost-setup.sh creds || log "uwaga: nie udało się utworzyć konta Web UI Sunshine"
fi

# --- stos graficzny i Sunshine ----------------------------------------------
if [ -x /usr/local/bin/streamhost-start.sh ]; then
  /usr/local/bin/streamhost-start.sh || log "uwaga: start stosu streamingu zgłosił problem"
else
  log "BŁĄD: brak /usr/local/bin/streamhost-start.sh"
fi

# --- launchery aplikacji z wolumenu (np. Prism w /home/streamhost/apps) ------
if [ -x /usr/local/bin/streamhost-apps.sh ]; then
  /usr/local/bin/streamhost-apps.sh ensure || true
fi

# --- tailscaled --------------------------------------------------------------
if command -v tailscaled >/dev/null 2>&1; then
  if ! pgrep -x tailscaled >/dev/null 2>&1; then
    if [ -e /dev/net/tun ]; then
      log "uruchamiam tailscaled"
      setsid tailscaled \
        --state=/var/lib/tailscale/tailscaled.state \
        --socket=/run/tailscale/tailscaled.sock \
        >>/var/log/tailscaled.log 2>&1 &
    else
      log "UWAGA: brak /dev/net/tun — Tailscale nie zostanie uruchomiony."
      log "Uruchom kontener z: --device /dev/net/tun --cap-add NET_ADMIN"
    fi
  fi
  for _ in $(seq 1 40); do
    [ -S /run/tailscale/tailscaled.sock ] && break
    sleep 0.2
  done
fi

# --- opcjonalne automatyczne logowanie Tailscale z TS_AUTHKEY ---------------
if [ -n "${TS_AUTHKEY:-}" ] && command -v tailscale >/dev/null 2>&1; then
  (
    for _ in $(seq 1 50); do
      [ -S /run/tailscale/tailscaled.sock ] && break
      sleep 0.2
    done
    if [ -S /run/tailscale/tailscaled.sock ] && ! tailscale ip -4 >/dev/null 2>&1; then
      log "TS_AUTHKEY ustawiony — łączę Tailscale w tle"
      tailscale up --authkey "$TS_AUTHKEY" --accept-dns=false \
        --hostname "${TS_HOSTNAME:-gpu-stream}" \
        >>/var/log/streamhost-tailscale-up.log 2>&1 || true
    fi
  ) &
fi

log "panel: http://0.0.0.0:${STREAMHOST_PANEL_PORT:-8080}"
log "stan: Sunshine + Xvfb ${DISPLAY_NUM}, audio PipeWire, tailscaled"
if [ -f "$SH_HOME/.sunshine_webui_pass" ]; then
  log "hasło Web UI Sunshine: $SH_HOME/.sunshine_webui_pass"
fi

exec python3 /opt/streamhost/panel/streamhost-panel.py
