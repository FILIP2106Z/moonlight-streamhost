#!/usr/bin/env bash
# =============================================================================
#  docker-setup.sh — konfiguracja runtime obrazu Docker
# =============================================================================
#  Instalowany jako /usr/local/bin/streamhost-setup.sh.
#  Fazy:
#    config  katalogi, sunshine.conf, apps.json, launchery zainstalowanych app
#    creds   konto Web UI Sunshine (admin + losowe hasło w .sunshine_webui_pass)
#  Wszystko idempotentne — istniejącej konfiguracji i haseł nie nadpisuje.
# =============================================================================
set -Eeuo pipefail

SH_USER="${STREAMHOST_USER:-streamhost}"
SH_HOME="${STREAMHOST_USER_HOME:-/home/streamhost}"
RUNDIR="${STREAMHOST_RUN_DIR:-/run/streamhost}"
CFG="$SH_HOME/.config/sunshine"
SUNSHINE_CONF="$CFG/sunshine.conf"
APPS_JSON="$CFG/apps.json"
PASS_FILE="$SH_HOME/.sunshine_webui_pass"
STATE_FILE="$CFG/sunshine_state.json"
DISPLAY_NUM="${STREAMHOST_DISPLAY:-:99}"

log() { printf '[setup] %s\n' "$*"; }

if [ -d /usr/lib/wsl/lib ]; then
  export LD_LIBRARY_PATH="/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

as_sh() {
  if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
    runuser -u "$SH_USER" -- env HOME="$SH_HOME" XDG_RUNTIME_DIR="$RUNDIR" "$@"
  else
    env HOME="$SH_HOME" XDG_RUNTIME_DIR="$RUNDIR" "$@"
  fi
}

fix_owner() {
  if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
    chown -R "$SH_USER:$SH_USER" "$1" 2>/dev/null || true
  fi
}

detect_encoder() {
  local enc="" smi=""
  if command -v nvidia-smi >/dev/null 2>&1; then
    smi="$(command -v nvidia-smi)"
  elif [ -x /usr/lib/wsl/lib/nvidia-smi ]; then
    smi=/usr/lib/wsl/lib/nvidia-smi
  fi
  if [ -n "$smi" ] && "$smi" -L >/dev/null 2>&1; then
    enc=nvenc
  else
    local pci=""
    pci="$(lspci -nn 2>/dev/null | grep -Ei 'vga|3d|display' || true)"
    if grep -qi nvidia <<<"$pci" && [ -e /dev/dri ] ; then
      enc=nvenc
    elif grep -qiE 'amd|ati|intel' <<<"$pci" && [ -e /dev/dri ]; then
      enc=vaapi
    fi
  fi
  printf '%s' "$enc"
}

setup_config() {
  mkdir -p "$SH_HOME" "$RUNDIR"
  if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
    chown "$SH_USER:$SH_USER" "$SH_HOME" "$RUNDIR" 2>/dev/null || true
  fi
  chmod 700 "$RUNDIR" 2>/dev/null || true

  for dir in "$SH_HOME/Desktop" "$SH_HOME/Documents" "$SH_HOME/Downloads" \
             "$SH_HOME/.config" "$SH_HOME/.local" "$SH_HOME/.local/bin" \
             "$SH_HOME/.local/share" "$SH_HOME/apps"; do
    mkdir -p "$dir"
    fix_owner "$dir"
  done
  mkdir -p "$CFG"
  fix_owner "$CFG"

  local encoder
  encoder="$(detect_encoder || true)"

  if [ ! -f "$SUNSHINE_CONF" ]; then
    log "tworzę $SUNSHINE_CONF (capture=x11${encoder:+, encoder=$encoder})"
    cat > "$SUNSHINE_CONF" <<EOF
# Sunshine — generowane przez tryb Docker moonlight-streamhost
address_family = ipv4
port = 47989
origin_web_ui_allowed = wan
capture = x11
${encoder:+encoder = $encoder}
minimum_fps_target = 0
max_bitrate = 150000
csrf_allowed_origins = https://localhost:47990
EOF
  fi

  if [ ! -f "$APPS_JSON" ]; then
    log "tworzę $APPS_JSON (Desktop, Terminal, Test Pattern)"
    cat > "$APPS_JSON" <<'EOF'
{
  "env": { "PATH": "$(PATH):$(HOME)/.local/bin" },
  "apps": [
    {
      "name": "Desktop",
      "image-path": "desktop.png",
      "prep-cmd": [
        { "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }
      ]
    },
    {
      "name": "Terminal",
      "cmd": "xterm -geometry 120x35 -fa Monospace -fs 12",
      "image-path": "desktop.png",
      "prep-cmd": [
        { "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }
      ]
    },
    {
      "name": "Test Pattern (1080p60)",
      "cmd": "ffplay -f lavfi -i testsrc2=size=1920x1080:rate=60 -fs",
      "image-path": "desktop.png"
    }
  ]
}
EOF
  fi
  fix_owner "$CFG"

  if [ -x /usr/local/bin/streamhost-apps.sh ]; then
    /usr/local/bin/streamhost-apps.sh ensure || true
  fi
  if id "$SH_USER" >/dev/null 2>&1; then
    # proste katalogi XDG dla gier (Steam/Prism)
    as_sh xdg-user-dirs-update >/dev/null 2>&1 || true
  fi
}

setup_creds() {
  mkdir -p "$CFG"
  if [ ! -s "$PASS_FILE" ]; then
    local pass
    pass="$(head -c9 /dev/urandom | base64 | tr -d '/+=')"
    if [ -z "$pass" ]; then pass="streamhost$$"; fi
    printf '%s\n' "$pass" > "$PASS_FILE"
    chmod 600 "$PASS_FILE"
    fix_owner "$PASS_FILE"
    log "wygenerowano hasło Web UI Sunshine ($PASS_FILE)"
  fi
  fix_owner "$CFG"
  chmod 700 "$PASS_FILE" 2>/dev/null || true

  if [ ! -s "$STATE_FILE" ]; then
    local pass
    pass="$(cat "$PASS_FILE")"
    log "tworzę konto Web UI Sunshine (user=admin)"
    # --creds zapisuje sunshine_state.json; nie blokuj startu, jeśli coś pójdzie źle
    if command -v timeout >/dev/null 2>&1; then
      timeout 25 runuser -u "$SH_USER" -- env HOME="$SH_HOME" XDG_RUNTIME_DIR="$RUNDIR" \
        DISPLAY=":$DISPLAY_NUM" sunshine --creds admin "$pass" \
        >>/var/log/sunshine.log 2>&1 || true
    else
      runuser -u "$SH_USER" -- env HOME="$SH_HOME" XDG_RUNTIME_DIR="$RUNDIR" \
        DISPLAY=":$DISPLAY_NUM" sunshine --creds admin "$pass" \
        >>/var/log/sunshine.log 2>&1 || true
    fi
    fix_owner "$CFG"
    if [ -s "$STATE_FILE" ]; then
      log "konto Web UI Sunshine gotowe (hasło: $PASS_FILE)"
    else
      log "uwaga: Sunshine nie zapisał sunshine_state.json — sprawdź /var/log/sunshine.log"
    fi
  fi
}

case "${1:-config}" in
  config) setup_config ;;
  creds)  setup_creds ;;
  all)    setup_config; setup_creds ;;
  *) echo "użycie: $0 config|creds|all" >&2; exit 1 ;;
esac
