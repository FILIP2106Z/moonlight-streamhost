#!/usr/bin/env bash
# Szybka diagnostyka hosta streamingu (Xorg headless albo Wayland).
set -uo pipefail
sec() { printf '\n=== %s ===\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# Tryb pracy: session.conf tworzy bootstrap tylko dla Waylanda
MODE=xorg
COMPOSITOR=""
SESSION_CONF=/etc/streamhost/session.conf
if [ -r "$SESSION_CONF" ]; then
  # shellcheck disable=SC1090
  . "$SESSION_CONF"
  MODE=wayland
fi
if [ "$MODE" = wayland ]; then
  SUN_USER=streamhost
  SUN_HOME=/home/streamhost
  RUNDIR=/run/streamhost
else
  SUN_USER=root
  SUN_HOME=/root
  RUNDIR=/run/user/0
fi

sec "Tryb"
printf 'wyświetlanie: %s%s\n' "$MODE" "${COMPOSITOR:+ ($COMPOSITOR)}"
printf 'użytkownik  : %s\n' "$SUN_USER"

sec "GPU"
nvidia-smi --query-gpu=name,driver_version,memory.used,memory.total --format=csv 2>/dev/null || lspci | grep -Ei 'vga|3d'

sec "Usługi"
if [ -d /run/systemd/system ]; then
  if [ "$MODE" = wayland ]; then
    systemctl is-active streamhost-compositor sunshine tailscaled 2>&1
  else
    systemctl is-active xorg-headless openbox pulseaudio-system sunshine tailscaled 2>&1
  fi
else
  for p in sunshine tailscaled; do
    printf '%-22s %s\n' "$p" "$(pgrep -x "$p" >/dev/null && echo active || echo inactive)"
  done
  if [ "$MODE" = wayland ]; then
    printf '%-22s %s\n' "streamhost-session" "$(pgrep -u "$SUN_USER" -f streamhost-session >/dev/null && echo active || echo inactive)"
  else
    printf '%-22s %s\n' "Xorg :0" "$([ -e /tmp/.X11-unix/X0 ] && echo active || echo inactive)"
  fi
fi

if [ "$MODE" = wayland ]; then
  sec "Wayland"
  if [ -r "$RUNDIR/session.env" ]; then
    # shellcheck disable=SC1090
    . "$RUNDIR/session.env"
    printf 'WAYLAND_DISPLAY=%s\n' "${WAYLAND_DISPLAY:-?}"
    if [ "$COMPOSITOR" = hyprland ] && have hyprctl; then
      runuser -u "$SUN_USER" -- env XDG_RUNTIME_DIR="$RUNDIR" HYPRLAND_INSTANCE_SIGNATURE="${HYPRLAND_INSTANCE_SIGNATURE:-}" hyprctl monitors 2>&1 | head -6
    elif [ "$COMPOSITOR" = sway ] && have swaymsg; then
      runuser -u "$SUN_USER" -- env XDG_RUNTIME_DIR="$RUNDIR" SWAYSOCK="${SWAYSOCK:-}" swaymsg -t get_outputs -r 2>/dev/null \
        | python3 -c 'import json,sys; [print(o["name"], "%sx%s@%s" % (o["current_mode"]["width"], o["current_mode"]["height"], o["current_mode"]["refresh"]//1000)) for o in json.load(sys.stdin)]' 2>/dev/null
    fi
  else
    echo "brak $RUNDIR/session.env — sesja jeszcze nie wystartowała?"
  fi
else
  sec "X / OpenGL"
  DISPLAY=:0 xdpyinfo 2>&1 | grep -E 'dimensions|depth of root'
  DISPLAY=:0 glxinfo -B 2>/dev/null | grep -E 'OpenGL renderer|OpenGL version'
fi

sec "Input (mysz/klawiatura z Moonlighta)"
printf '/dev/uinput: '; ls -l /dev/uinput 2>&1
if [ "$MODE" = wayland ]; then
  printf 'użytkownik %s grupy: %s\n' "$SUN_USER" "$(id -nG "$SUN_USER" 2>/dev/null || echo '?')"
  if [ -f /etc/systemd/system/streamhost-seatd.service ] && [ -d /run/systemd/system ]; then
    printf 'streamhost-seatd: %s\n' "$(systemctl is-active streamhost-seatd.service 2>&1)"
  fi
  printf 'socket seatd: %s\n' "$([ -S /run/seatd.sock ] && echo obecny || echo BRAK)"
  printf 'urządzenia Sunshine w /dev/input: '
  for f in /dev/input/by-id/*; do
    case "$f" in *[Ss]unshine*) printf '%s ' "$(basename "$f")" ;; esac
  done
  echo
  if [ -n "${SWAYSOCK:-}" ] && [ "$COMPOSITOR" = sway ] && have swaymsg; then
    printf 'sway get_inputs: '
    runuser -u "$SUN_USER" -- env XDG_RUNTIME_DIR="$RUNDIR" SWAYSOCK="$SWAYSOCK" swaymsg -t get_inputs -r 2>/dev/null \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d), "urz.", [i.get("name") for i in d])' 2>/dev/null || echo "nie odpowiada"
  elif [ "$COMPOSITOR" = hyprland ] && have hyprctl; then
    printf 'hyprctl devices: '
    runuser -u "$SUN_USER" -- env XDG_RUNTIME_DIR="$RUNDIR" HYPRLAND_INSTANCE_SIGNATURE="${HYPRLAND_INSTANCE_SIGNATURE:-}" hyprctl devices -j 2>/dev/null \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); print("kb:", [k.get("name") for k in d.get("keyboards",[])], "| mice:", [m.get("name") for m in d.get("mice",[])])' 2>/dev/null || echo "nie odpowiada"
  fi
  echo "interpretacja: brak urządzeń Sunshine = Sunshine nie otwiera /dev/uinput (grupy/reguły udev);"
  echo "               urządzenia w /dev/input, ale kompozytor ich nie widzi = backend libinput/seatd (session.log: linie 'input:')."
else
  echo "(Xorg czyta /dev/input bezpośrednio; szczegóły w docs/TROUBLESHOOTING.md)"
fi

sec "Audio"
if have pactl; then
  PSRV=""
  for cand in "unix:${RUNDIR}/pulse/native" "unix:/run/pulse/native"; do
    if [ -S "${cand#unix:}" ] && PULSE_SERVER="$cand" pactl info >/dev/null 2>&1; then
      PSRV="$cand"; break
    fi
  done
  if [ -n "$PSRV" ]; then
    PULSE_SERVER="$PSRV" pactl info 2>&1 | grep -E 'Default Sink|Default Source' || true
    printf 'sinki Sunshine: '
    for s in sink-sunshine-stereo sink-sunshine-surround51 sink-sunshine-surround71; do
      if [ "$(PULSE_SERVER="$PSRV" pactl list short sinks 2>/dev/null | awk -v s="$s" '$2 == s {print $2; exit}')" = "$s" ]; then
        printf '%s OK  ' "$s"
      else
        printf '%s BRAK  ' "$s"
      fi
    done
    echo "(BRAK = stream niemy dla tego trybu; naprawia streamhost-audio.sh / ponowna instalacja)"
  else
    echo "brak serwera audio (pactl info nie odpowiada na żadnym sockecie)"
  fi
else
  echo "brak pactl w systemie (pakiet pulseaudio-utils / libpulse) — audio niediagnostyczne"
fi

sec "Porty Sunshine"
ss -tlnp 2>/dev/null | grep -E '4798|4799' || echo "brak nasłuchu!"

sec "Tailscale"
if have tailscale; then
  tailscale status 2>&1 | head -5
  tailscale ip -4 2>&1
else
  echo "brak tailscale"
fi

sec "Enkoder (log Sunshine)"
grep -E 'Found .* encoder' "$SUN_HOME/.config/sunshine/sunshine.log" 2>/dev/null | tail -2 || echo "brak logu"

if [ "${GPU_VENDOR:-nvidia}" = nvidia ] || nvidia-smi >/dev/null 2>&1; then
  sec "Test NVENC 5 s"
  ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=60 -t 5 \
    -c:v h264_nvenc -preset p4 -b:v 20M -y /tmp/verify-nvenc.mp4 2>&1 | tail -2 \
    && echo "NVENC OK ($(du -h /tmp/verify-nvenc.mp4 2>/dev/null | cut -f1))" || echo "NVENC FAIL"
fi
