#!/usr/bin/env bash
# =============================================================================
#  stream-mode.sh — dynamiczna rozdzielczość/odświeżanie zależna od klienta
# =============================================================================
#  Sunshine wywołuje ten skrypt przez "prep-cmd" i przekazuje żądania klienta
#  w zmiennych środowiskowych:
#     SUNSHINE_CLIENT_WIDTH  SUNSHINE_CLIENT_HEIGHT  SUNSHINE_CLIENT_FPS
#     SUNSHINE_CLIENT_HDR    SUNSHINE_CLIENT_NAME
#
#  Efekt: host przełącza wyjście na dokładnie taki tryb, o jaki prosi Moonlight,
#  więc klient nie skaluje obrazu, a NVENC/VAAPI koduje natywną rozdzielczość.
#
#  Uwaga (zweryfikowane w docs Sunshine): przy capture "wlr" (Wayland) wyjście
#  powinno odświeżać ≥1.5× szybciej niż stream — ustawiamy 2× FPS klienta.
#
#  Użycie:
#    SUNSHINE_CLIENT_WIDTH=2560 SUNSHINE_CLIENT_HEIGHT=1440 SUNSHINE_CLIENT_FPS=120 \
#      ./stream-mode.sh
#    ./stream-mode.sh --reset      # powrót do trybu domyślnego
# =============================================================================
set -Eeuo pipefail

# Stan trzymamy w katalogu runtime sesji, żeby działał też jako user 'streamhost'
# (Wayland); root na X11 dostaje ten sam plik przez /var/lib/streamhost.
STATE="${STREAM_STATE:-${XDG_RUNTIME_DIR:-/var/lib/streamhost}/display-mode.state}"
DEFAULT_MODE="${STREAM_DEFAULT_MODE:-}"
# Tryb domyślny bierz z konfiguracji sesji (bootstrap zapisuje MODE/REFRESH),
# chyba że ktoś podał STREAM_DEFAULT_MODE jawnie.
if [ -z "$DEFAULT_MODE" ] && [ -r /etc/streamhost/session.conf ]; then
  # shellcheck disable=SC1091
  . /etc/streamhost/session.conf
  if [ -n "${MODE:-}" ] && [ -n "${REFRESH:-}" ]; then
    DEFAULT_MODE="${MODE}_${REFRESH}"
  fi
fi
DEFAULT_MODE="${DEFAULT_MODE:-1920x1080_60}"

msg() { printf '[stream-mode] %s\n' "$*"; }

# Sinki Sunshine (stereo/5.1/7.1) potrafią zniknąć po rozłączeniu klienta
# (cleanup Sunshine/PipeWire — zaobserwowane w kontenerze 2026-12-15).
# prep-cmd wykonuje się przed każdą sesją, więc to jedyne gwarantowane
# miejsce na ich odtworzenie. Helper jest idempotentny i zawsze exit 0.
ensure_audio_sinks() {
  if [ -x /usr/local/bin/streamhost-audio.sh ]; then
    /usr/local/bin/streamhost-audio.sh --sinks-only >/dev/null 2>&1 || true
  fi
}
save_state() { printf '%s\n' "$1" > "$STATE" 2>/dev/null || true; }

# --- modeline awaryjny, gdy w systemie nie ma 'cvt' (wartości z cvt -r) ------
fallback_modeline() {
  case "$1" in
    1280x720_60)    echo '"1280x720_60"   63.75  1280 1328 1360 1440  720 723 728 741 +hsync -vsync' ;;
    1280x720_120)   echo '"1280x720_120"  131.50 1280 1328 1360 1440  720 723 728 763 +hsync -vsync' ;;
    1920x1080_60)   echo '"1920x1080_60"  138.50 1920 1968 2000 2080  1080 1083 1088 1111 +hsync -vsync' ;;
    1920x1080_120)  echo '"1920x1080_120" 285.25 1920 1968 2000 2080  1080 1083 1088 1144 +hsync -vsync' ;;
    1920x1080_144)  echo '"1920x1080_144" 452.50 1920 2088 2296 2672  1080 1083 1088 1177 -hsync +vsync' ;;
    2560x1440_60)   echo '"2560x1440_60"  241.50 2560 2608 2640 2720  1440 1443 1448 1481 +hsync -vsync' ;;
    2560x1440_120)  echo '"2560x1440_120" 497.25 2560 2608 2640 2720  1440 1443 1448 1525 +hsync -vsync' ;;
    2560x1440_144)  echo '"2560x1440_144" 808.75 2560 2792 3072 3584  1440 1443 1448 1568 -hsync +vsync' ;;
    3840x2160_60)   echo '"3840x2160_60"  533.00 3840 3888 3920 4000  2160 2163 2168 2222 +hsync -vsync' ;;
    3840x2160_120)  echo '"3840x2160_120" 1097.25 3840 3888 3920 4000 2160 2163 2168 2287 +hsync -vsync' ;;
    *) return 1 ;;
  esac
}

# --- wygeneruj modeline: najpierw cvt, potem tabela --------------------------
gen_modeline() {
  local w="$1" h="$2" fps="$3" name="${1}x${2}_${3}" out=""
  if command -v cvt >/dev/null 2>&1; then
    if [ "$fps" -le 120 ]; then
      out="$(cvt -r "$w" "$h" "$fps" 2>/dev/null | tail -1 | sed 's/^Modeline //')"
    fi
    [ -z "$out" ] && out="$(cvt "$w" "$h" "$fps" 2>/dev/null | tail -1 | sed 's/^Modeline //')"
    if [ -n "$out" ]; then
      # podmiana nazwy trybu na unikalną (cvt zwraca np. "1920x1080R")
      printf '"%s" %s\n' "$name" "${out#*\" }"
      return 0
    fi
  fi
  fallback_modeline "$name" && return 0
  return 1
}

# --- X11 ---------------------------------------------------------------------
apply_x11() {
  local w="$1" h="$2" fps="$3"
  command -v xrandr >/dev/null 2>&1 || { msg "brak xrandr"; return 1; }
  local out
  out="$(xrandr 2>/dev/null | awk '/ connected/{print $1; exit}')"
  [ -n "$out" ] || { msg "brak podłączonego wyjścia X"; return 1; }

  # 1) czy tryb z żądanym odświeżaniem już istnieje?
  local modes
  modes="$(xrandr 2>/dev/null | awk -v o="$out" '$0 ~ o {f=1} f&&/^[^ ]/&&$0!~o{f=0} f')"
  if grep -qE "^[[:space:]]+${w}x${h}.*${fps}\.[0-9]+\*?" <<< "$modes"; then
    xrandr --output "$out" --mode "${w}x${h}" --rate "$fps" 2>/dev/null \
      && { msg "X11: $out -> ${w}x${h}@${fps} (tryb istniał)"; save_state "$out|${w}x${h}|$fps"; return 0; }
  fi

  # 2) dorób modeline i dodaj tryb
  local ml name
  ml="$(gen_modeline "$w" "$h" "$fps")" || { msg "nie umiem wyliczyć modeline dla ${w}x${h}@${fps}"; return 1; }
  name="$(printf '%s' "$ml" | sed -E 's/^"([^"]+)".*/\1/')"
  if ! grep -q "^[[:space:]]*${name} " <<< "$(xrandr 2>/dev/null)"; then
    # shellcheck disable=SC2086  # modeline musi rozpaść się na argumenty
    xrandr --newmode $ml 2>/dev/null || msg "newmode ${name}: już istnieje lub odrzucony"
    xrandr --addmode "$out" "$name" 2>/dev/null || true
  fi
  if xrandr --output "$out" --mode "$name" 2>/dev/null; then
    msg "X11: $out -> $name"
    save_state "$out|$name|$fps"
    return 0
  fi
  # 3) ostatnia szansa: zmiana rozdzielczości bez konkretnego odświeżania
  xrandr --output "$out" --mode "${w}x${h}" 2>/dev/null \
    && { msg "X11: $out -> ${w}x${h} (bez gwarancji ${fps} Hz)"; save_state "$out|${w}x${h}|"; return 0; }
  msg "X11: nie udało się ustawić ${w}x${h}@${fps}"
  return 1
}

# --- Wayland: Hyprland i sway -------------------------------------------------
# Przy capture "wlr" wyjście ma odświeżać ≥1.5× szybciej niż stream, więc
# ustawiamy 2× FPS klienta. Oba kompozytory przyjmują tryb bez fizycznego EDID.
apply_hyprland() {
  local w="$1" h="$2" fps="$3" out target
  out="$(hyprctl -j monitors 2>/dev/null | python3 -c \
        'import json,sys; m=json.load(sys.stdin); print(m[0]["name"] if m else "")' 2>/dev/null || true)"
  [ -n "$out" ] || { msg "Hyprland: brak monitora"; return 1; }
  target=$(( fps * 2 ))
  if hyprctl keyword monitor "${out},${w}x${h}@${target},auto,1" >/dev/null 2>&1; then
    msg "Hyprland: $out -> ${w}x${h}@${target} (stream ${fps} fps)"
    save_state "$out|${w}x${h}|$target"
    return 0
  fi
  hyprctl keyword monitor "${out},${w}x${h}@${fps},auto,1" >/dev/null 2>&1 \
    && { msg "Hyprland: $out -> ${w}x${h}@${fps}"; save_state "$out|${w}x${h}|$fps"; return 0; }
  return 1
}

apply_sway() {
  local w="$1" h="$2" fps="$3" out target
  out="$(swaymsg -t get_outputs -r 2>/dev/null | python3 -c \
        'import json,sys; o=json.load(sys.stdin); print(o[0]["name"] if o else "")' 2>/dev/null || true)"
  [ -n "$out" ] || { msg "sway: brak wyjścia"; return 1; }
  target=$(( fps * 2 ))
  if swaymsg output "$out" resolution "${w}x${h}@${target}Hz" >/dev/null 2>&1; then
    msg "sway: $out -> ${w}x${h}@${target} (stream ${fps} fps)"
    save_state "$out|${w}x${h}|$target"
    return 0
  fi
  if swaymsg output "$out" resolution "${w}x${h}@${fps}Hz" >/dev/null 2>&1; then
    msg "sway: $out -> ${w}x${h}@${fps}"
    save_state "$out|${w}x${h}|$fps"
    return 0
  fi
  swaymsg output "$out" resolution "${w}x${h}" >/dev/null 2>&1 \
    && { msg "sway: $out -> ${w}x${h} (bez gwarancji ${fps} Hz)"; save_state "$out|${w}x${h}|"; return 0; }
  msg "sway: nie udało się ustawić ${w}x${h}@${fps}"
  return 1
}

apply_wayland() {
  if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && command -v hyprctl >/dev/null 2>&1; then
    apply_hyprland "$1" "$2" "$3"
  elif [ -n "${SWAYSOCK:-}" ] && command -v swaymsg >/dev/null 2>&1; then
    apply_sway "$1" "$2" "$3"
  else
    msg "Wayland bez hyprctl/swaymsg — pomijam zmianę trybu (ustaw ręcznie)"
    return 1
  fi
}

# --- main --------------------------------------------------------------------
if [ "${1:-}" = "--reset" ]; then
  if [ -f "$STATE" ]; then
    IFS='|' read -r out _mode _ < "$STATE" || true
    rm -f "$STATE"
    DEF_W="${DEFAULT_MODE%%x*}"
    DEF_REST="${DEFAULT_MODE#*x}"          # np. 1080_60
    DEF_H="${DEF_REST%%_*}"
    DEF_FPS="${DEF_REST#*_}"
    [ "$DEF_FPS" = "$DEF_REST" ] && DEF_FPS=60
    if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && command -v hyprctl >/dev/null 2>&1; then
      hyprctl keyword monitor "${out},${DEF_W}x${DEF_H}@${DEF_FPS},auto,1" >/dev/null 2>&1 || true
    elif [ -n "${SWAYSOCK:-}" ] && command -v swaymsg >/dev/null 2>&1; then
      swaymsg output "${out:-HEADLESS-1}" resolution "${DEF_W}x${DEF_H}@${DEF_FPS}Hz" >/dev/null 2>&1 || true
    elif [ -n "${DISPLAY:-}" ] && command -v xrandr >/dev/null 2>&1; then
      xrandr --output "${out:-}" --mode "${DEF_W}x${DEF_H}" 2>/dev/null || true
    fi
    msg "tryb przywrócony (${DEFAULT_MODE})"
  fi
  exit 0
fi

W="${SUNSHINE_CLIENT_WIDTH:-}"
H="${SUNSHINE_CLIENT_HEIGHT:-}"
FPS="${SUNSHINE_CLIENT_FPS:-60}"

if [ -z "$W" ] || [ -z "$H" ]; then
  msg "brak SUNSHINE_CLIENT_WIDTH/HEIGHT — uruchomione ręcznie?"
  msg "przykład: SUNSHINE_CLIENT_WIDTH=1920 SUNSHINE_CLIENT_HEIGHT=1080 SUNSHINE_CLIENT_FPS=120 $0"
  exit 0
fi

# sanity: tryby spoza rozsądku psują Xorg
# UWAGA: od tego miejsca skrypt NIGDY nie kończy się błędem. Sunshine
# traktuje niezerowy exit prep-cmd jako przerwanie sesji — Moonlight
# wtedy w ogóle się nie łączy, choć jedyne, co się nie udało, to zmiana
# rozdzielczości. Dopasowanie trybu jest best-effort: jak się nie da,
# strumień idzie w trybie domyślnym kompozytora.
case "$W" in ''|*[!0-9]*) msg "zła szerokość: $W — pomijam zmianę trybu"; exit 0 ;; esac
case "$H" in ''|*[!0-9]*) msg "zła wysokość: $H — pomijam zmianę trybu"; exit 0 ;; esac
[ "$FPS" -ge 24 ] 2>/dev/null || FPS=60
[ "$FPS" -le 240 ] 2>/dev/null || FPS=240

ensure_audio_sinks

msg "klient: ${SUNSHINE_CLIENT_NAME:-?} -> ${W}x${H}@${FPS} Hz${SUNSHINE_CLIENT_HDR:+ HDR=$SUNSHINE_CLIENT_HDR}"

if [ "${SUNSHINE_CLIENT_HDR:-0}" = "1" ] && [ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
  msg "HDR: klient prosi o HDR — to wyjście/X11 tego nie obsłuży, strumień będzie SDR"
fi

if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || [ -n "${SWAYSOCK:-}" ]; then
  apply_wayland "$W" "$H" "$FPS" \
    || msg "nie udało się ustawić ${W}x${H}@${FPS} — strumień idzie w trybie domyślnym (sprawdź kompozytor: scripts/verify.sh)"
elif [ -n "${WAYLAND_DISPLAY:-}" ]; then
  msg "Wayland bez znanego kompozytora — pomijam zmianę trybu (ustaw ręcznie)"
else
  apply_x11 "$W" "$H" "$FPS" \
    || msg "nie udało się ustawić ${W}x${H}@${FPS} — strumień idzie w trybie domyślnym (sprawdź Xorg: scripts/verify.sh)"
fi
exit 0
