#!/usr/bin/env bash
# =============================================================================
#  docker-stop.sh — zatrzymanie stosu w kontenerze (tryb Docker)
# =============================================================================
#  Instalowany jako /usr/local/bin/streamhost-stop.sh.
set -u
SH_USER="${STREAMHOST_USER:-streamhost}"
pkill -u "$SH_USER" -x sunshine 2>/dev/null || true
pkill -u "$SH_USER" -x openbox 2>/dev/null || true
pkill -u "$SH_USER" -f streamhost-sni.py 2>/dev/null || true
pkill -u "$SH_USER" -x pipewire-pulse 2>/dev/null || true
pkill -u "$SH_USER" -x wireplumber 2>/dev/null || true
pkill -u "$SH_USER" -x pipewire 2>/dev/null || true
pkill -u "$SH_USER" -f 'dbus-daemon --session' 2>/dev/null || true
pkill -u "$SH_USER" -f 'Xvfb :99' 2>/dev/null || true
echo "streamhost: zatrzymane"
