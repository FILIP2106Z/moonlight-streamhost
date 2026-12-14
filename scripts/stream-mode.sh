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

STATE=/var/lib/streamhost/display-mode.state
DEFAULT_MODE="${STREAM_DEFAULT_MODE:-1920x1080_60}"

msg() { printf '[stream-mode] %s\n' "$*"; }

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
  if xrandr 2>/dev/null | awk -v o="$out" '$0 ~ o {f=1} f&&/^[^ ]/&&$0!~o{f=0} f' \
       | grep -qE "^[[:space:]]+${w}x${h}.*${fps}\.[0-9]+\*?"; then
    xrandr --output "$out" --mode "${w}x${h}" --rate "$fps" 2>/dev/null \
      && { msg "X11: $out -> ${w}x${h}@${fps} (tryb istniał)"; echo "$out|${w}x${h}|$fps" > "$STATE"; return 0; }
  fi

  # 2) dorób modeline i dodaj tryb
  local ml name
  ml="$(gen_modeline "$w" "$h" "$fps")" || { msg "nie umiem wyliczyć modeline dla ${w}x${h}@${fps}"; return 1; }
  name="$(printf '%s' "$ml" | sed -E 's/^"([^"]+)".*/\1/')"
  if ! xrandr 2>/dev/null | grep -q "^[[:space:]]*${name} "; then
    xrandr --newmode $ml 2>/dev/null || msg "newmode ${name}: już istnieje lub odrzucony"
    xrandr --addmode "$out" "$name" 2>/dev/null || true
  fi
  if xrandr --output "$out" --mode "$name" 2>/dev/null; then
    msg "X11: $out -> $name"
    echo "$out|$name|$fps" > "$STATE"
    return 0
  fi
  # 3) ostatnia szansa: zmiana rozdzielczości bez konkretnego odświeżania
  xrandr --output "$out" --mode "${w}x${h}" 2>/dev/null \
    && { msg "X11: $out -> ${w}x${h} (bez gwarancji ${fps} Hz)"; echo "$out|${w}x${h}|" > "$STATE"; return 0; }
  msg "X11: nie udało się ustawić ${w}x${h}@${fps}"
  return 1
}

# --- Wayland (Hyprland) ------------------------------------------------------
apply_wayland() {
  local w="$1" h="$2" fps="$3" out target
  command -v hyprctl >/dev/null 2>&1 || { msg "brak hyprctl (nie-Hyprland)"; return 1; }
  out="$(hyprctl -j monitors 2>/dev/null | python3 -c \
        'import json,sys; m=json.load(sys.stdin); print(m[0]["name"] if m else "")' 2>/dev/null || true)"
  [ -n "$out" ] || { msg "Hyprland: brak monitora"; return 1; }
  # 2x odświeżanie: capture "wlr" nie duplikuje klatek (docs Sunshine)
  target=$(( fps * 2 ))
  if hyprctl keyword monitor "${out},${w}x${h}@${target},auto,1" >/dev/null 2>&1; then
    msg "Hyprland: $out -> ${w}x${h}@${target} (stream ${fps} fps)"
    echo "$out|${w}x${h}|$target" > "$STATE"
    return 0
  fi
  hyprctl keyword monitor "${out},${w}x${h}@${fps},auto,1" >/dev/null 2>&1 \
    && { msg "Hyprland: $out -> ${w}x${h}@${fps}"; echo "$out|${w}x${h}|$fps" > "$STATE"; return 0; }
  return 1
}

# --- main --------------------------------------------------------------------
if [ "${1:-}" = "--reset" ]; then
  if [ -f "$STATE" ]; then
    IFS='|' read -r out _mode _ < "$STATE" || true
    rm -f "$STATE"
    if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && command -v hyprctl >/dev/null 2>&1; then
      hyprctl keyword monitor "${out},${DEFAULT_MODE//_/@},auto,1" >/dev/null 2>&1 || true
    elif [ -n "${DISPLAY:-}" ] && command -v xrandr >/dev/null 2>&1; then
      xrandr --output "${out:-}" --mode "${DEFAULT_MODE%_*}" 2>/dev/null || true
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
case "$W" in ''|*[!0-9]*) msg "zła szerokość: $W"; exit 1 ;; esac
case "$H" in ''|*[!0-9]*) msg "zła wysokość: $H"; exit 1 ;; esac
[ "$FPS" -ge 24 ] 2>/dev/null || FPS=60
[ "$FPS" -le 240 ] 2>/dev/null || FPS=240

msg "klient: ${SUNSHINE_CLIENT_NAME:-?} -> ${W}x${H}@${FPS} Hz${SUNSHINE_CLIENT_HDR:+ HDR=$SUNSHINE_CLIENT_HDR}"

if [ "${SUNSHINE_CLIENT_HDR:-0}" = "1" ]; then
  msg "HDR: klient prosi o HDR — na X11 headless to nie jest dostępne (strumień będzie SDR)"
fi

if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
  apply_wayland "$W" "$H" "$FPS" || exit 1
elif [ -n "${WAYLAND_DISPLAY:-}" ]; then
  msg "Wayland bez hyprctl — pomijam zmianę trybu (ustaw ręcznie w kompozytorze)"
else
  apply_x11 "$W" "$H" "$FPS" || exit 1
fi
