#!/usr/bin/env bash
# =============================================================================
#  docker-start.sh — start stosu streamingu w kontenerze (tryb Docker)
# =============================================================================
#  Instalowany jako /usr/local/bin/streamhost-start.sh.
#  Uruchamia jako użytkownik streamhost: Xvfb :99, sesyjny D-Bus + PipeWire
#  (sinki Sunshine stereo/5.1/7.1), watcher SNI, openbox i Sunshine (X11/XTest).
#  Bez systemd, bez /dev/uinput i /dev/input — input idzie przez XTest.
#  Idempotentny: można wołać wielokrotnie.
# =============================================================================
set -u

SH_USER="${STREAMHOST_USER:-streamhost}"
SH_HOME="${STREAMHOST_USER_HOME:-/home/streamhost}"
RUNDIR="${STREAMHOST_RUN_DIR:-/run/streamhost}"
DISPLAY_NUM="${STREAMHOST_DISPLAY:-:99}"
DISPLAY_NUM="${DISPLAY_NUM#:}"
RESOLUTION="${STREAMHOST_RESOLUTION:-1920x1080}"

case "$RESOLUTION" in
  *x*) ;;
  *) RESOLUTION=1920x1080 ;;
esac
RES_W="${RESOLUTION%x*}"
RES_H="${RESOLUTION#*x}"
case "${RES_W}${RES_H}" in
  ''|*[!0-9]*) RESOLUTION=1920x1080 ;;
esac

if [ -d /usr/lib/wsl/lib ]; then
  export LD_LIBRARY_PATH="/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

run_as_sh() {
  if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
    if command -v runuser >/dev/null 2>&1; then
      runuser -u "$SH_USER" -- env HOME="$SH_HOME" XDG_RUNTIME_DIR="$RUNDIR" "$@"
    else
      su -s /bin/bash "$SH_USER" -c "$(printf '%q ' "$@")"
    fi
  else
    env HOME="$SH_HOME" XDG_RUNTIME_DIR="$RUNDIR" "$@"
  fi
}

mkdir -p "$RUNDIR" /tmp/.X11-unix /var/log
chmod 1777 /tmp/.X11-unix 2>/dev/null || true
if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
  chown "$SH_USER:$SH_USER" "$RUNDIR" 2>/dev/null || true
fi
chmod 700 "$RUNDIR" 2>/dev/null || true

# --- Xvfb :99 (czysty userspace, bez VT) ------------------------------------
if ! pgrep -f "Xvfb :$DISPLAY_NUM" >/dev/null 2>&1; then
  rm -f "/tmp/.X11-unix/X$DISPLAY_NUM" 2>/dev/null || true
  run_as_sh setsid Xvfb ":$DISPLAY_NUM" -screen 0 "${RESOLUTION}x24" \
    -nolisten tcp -ac >>/var/log/xvfb.log 2>&1 &
fi
for _ in $(seq 1 60); do
  [ -e "/tmp/.X11-unix/X$DISPLAY_NUM" ] && break
  sleep 0.2
done

# --- audio: D-Bus + PipeWire + sinki Sunshine --------------------------------
if [ -x /usr/local/bin/streamhost-audio.sh ]; then
  run_as_sh /usr/local/bin/streamhost-audio.sh >>/var/log/streamhost-audio.log 2>&1 || true
fi
for _ in $(seq 1 40); do
  [ -S "$RUNDIR/pulse/native" ] && break
  sleep 0.2
done
DBUS_ADDR="$(cat "$RUNDIR/dbus.addr" 2>/dev/null || true)"

# --- watcher SNI (tray Qt Sunshine nie zabija procesu) -----------------------
if [ -x /usr/local/bin/streamhost-sni.py ] && ! pgrep -u "$SH_USER" -f streamhost-sni.py >/dev/null 2>&1; then
  run_as_sh env DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
    setsid python3 /usr/local/bin/streamhost-sni.py >>/var/log/streamhost-sni.log 2>&1 &
fi

# --- openbox + tło -----------------------------------------------------------
run_as_sh env DISPLAY=":$DISPLAY_NUM" xsetroot -solid '#1b1b24' >/dev/null 2>&1 || true
if ! pgrep -u "$SH_USER" -x openbox >/dev/null 2>&1; then
  run_as_sh env DISPLAY=":$DISPLAY_NUM" setsid openbox >>/var/log/openbox.log 2>&1 &
fi

# --- Sunshine jako streamhost (X11 + XTest + PipeWire) -----------------------
if ! pgrep -u "$SH_USER" -x sunshine >/dev/null 2>&1; then
  run_as_sh env DISPLAY=":$DISPLAY_NUM" DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
    PULSE_SERVER="unix:$RUNDIR/pulse/native" PULSE_COOKIE=/dev/null \
    setsid sunshine >>/var/log/sunshine.log 2>&1 &
fi
for _ in $(seq 1 80); do
  ss -tln 2>/dev/null | grep -q ':47989' && break
  sleep 0.25
done

echo "streamhost: X=$DISPLAY_NUM($([ -e "/tmp/.X11-unix/X$DISPLAY_NUM" ] && echo ok || echo fail)) sunshine=$(pgrep -u "$SH_USER" -x sunshine >/dev/null 2>&1 && echo ok || echo fail)"
