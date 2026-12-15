#!/usr/bin/env bash
# =============================================================================
#  streamhost-audio.sh — sesyjny stos audio + sinki Sunshine (stereo / 5.1 / 7.1)
# =============================================================================
#  Sunshine przechwytuje dźwięk z monitora sinka o nazwie zależnej od
#  konfiguracji klienta: sink-sunshine-stereo, sink-sunshine-surround51
#  (5.1) albo sink-sunshine-surround71 (7.1). Tworzy je sam przez
#  load-module module-null-sink — ale pipewire-pulse często odmawia
#  module-load ("Not supported"), a bez sinków stream jest niemy:
#    "Couldn't set default-sink [sink-sunshine-stereo]: Not supported"
#  Dlatego helper wstępnie tworzy wszystkie trzy sinki (idempotentnie) —
#  Sunshine znajduje istniejące i tylko ustawia aktywny jako domyślny.
#
#  Tryby:
#    (bez arg.)     pełny start dla bieżącego użytkownika: sesyjny D-Bus
#                   (jeśli brak), pipewire, wireplumber, pipewire-pulse,
#                   potem sinki. Używane w sesji Wayland i w kontenerze.
#    --sinks-only   tylko sinki na już działającym serwerze (PULSE_SERVER
#                   z env) — systemowy PulseAudio w trybie Xorg (systemd).
#
#  Zawsze kończy się kodem 0: audio jest best-effort i nie może wywalać
#  sesji ani streamu. Wymaga `pactl` (pakiet pulseaudio-utils / libpulse).
# =============================================================================
set -u

have() { command -v "$1" >/dev/null 2>&1; }
log()  { printf '[audio] %s\n' "$*"; }

SINKS_ONLY=0
[ "${1:-}" = "--sinks-only" ] && SINKS_ONLY=1

RUNDIR="${XDG_RUNTIME_DIR:-/run/streamhost}"
mkdir -p "$RUNDIR" 2>/dev/null || true
# PulseAudio/PipeWire-pulse w prywatnym rundirze: cookie z home może nie
# istnieć — /dev/null to wzorzec używany przez nasze unity Sunshine.
if [ -z "${PULSE_COOKIE:-}" ] || [ ! -r "${PULSE_COOKIE}" ]; then
  export PULSE_COOKIE=/dev/null
fi

UID_NOW="$(id -u)"

start_dbus() {
  # WirePlumber bez sesyjnego D-Busa umiera ("disconnected from pipewire").
  # Forma bez --fork + --print-address=1 działa na starym dbusie 1.12,
  # gdzie nagie --print-address/--print-pid są błędnie parsowane.
  if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    return 0
  fi
  have dbus-daemon || return 0
  if [ ! -S "$RUNDIR/bus" ]; then
    setsid dbus-daemon --session --address="unix:path=$RUNDIR/bus" \
      --print-address=1 >"$RUNDIR/dbus.addr" 2>/dev/null &
    local _
    for _ in $(seq 1 25); do
      [ -S "$RUNDIR/bus" ] && [ -s "$RUNDIR/dbus.addr" ] && break
      sleep 0.2
    done
  fi
  if [ -S "$RUNDIR/bus" ]; then
    if [ -s "$RUNDIR/dbus.addr" ]; then
      DBUS_SESSION_BUS_ADDRESS="$(head -1 "$RUNDIR/dbus.addr")"
    else
      # Bus działa, ale nie znamy GUID z pliku — goła ścieżka też jest
      # akceptowanym adresem po stronie klienta.
      DBUS_SESSION_BUS_ADDRESS="unix:path=$RUNDIR/bus"
    fi
    export DBUS_SESSION_BUS_ADDRESS
    log "dbus sesyjny: $DBUS_SESSION_BUS_ADDRESS"
  fi
}

start_pipewire_stack() {
  if ! have pipewire || ! have pipewire-pulse; then
    log "brak pipewire/pipewire-pulse — pomijam start stosu PipeWire"
    return 1
  fi
  # Kolejność ma znaczenie: najpierw pipewire (i jego socket), dopiero
  # potem wireplumber i pipewire-pulse — inaczej wireplumber rozłącza się
  # i kończy przed gotowością kernela.
  if ! pgrep -u "$UID_NOW" -x pipewire >/dev/null 2>&1; then
    setsid pipewire &
    log "start: pipewire"
  fi
  local _
  for _ in $(seq 1 25); do
    [ -S "$RUNDIR/pipewire-0" ] && break
    sleep 0.2
  done
  if have wireplumber && ! pgrep -u "$UID_NOW" -x wireplumber >/dev/null 2>&1; then
    setsid wireplumber &
    log "start: wireplumber"
  fi
  if ! pgrep -u "$UID_NOW" -x pipewire-pulse >/dev/null 2>&1; then
    setsid pipewire-pulse &
    log "start: pipewire-pulse"
  fi
  if [ -z "${PULSE_SERVER:-}" ] && [ -S "$RUNDIR/pulse/native" ]; then
    export PULSE_SERVER="unix:$RUNDIR/pulse/native"
  fi
}

wait_audio_server() {
  have pactl || return 1
  local _
  for _ in $(seq 1 50); do
    pactl info >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  return 1
}

ensure_sunshine_sink() {  # $1=nazwa  $2=kanaly  $3=mapa kanalow (pulse)  $4=pozycje (pw-cli)
  local name="$1" channels="$2" cmap="$3" pos="$4"
  if pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -qx "$name"; then
    log "sink $name już istnieje"
    return 0
  fi
  if pactl load-module module-null-sink sink_name="$name" \
       sink_properties="device.description=Streamhost $name" \
       channels="$channels" channel_map="$cmap" \
       format=s16le rate=48000 >/dev/null 2>&1; then
    log "utworzono sink $name (${channels}ch)"
    return 0
  fi
  # Fallback: natywny PipeWire null-sink (gdy backend odmawia module-load).
  if have pw-cli; then
    if pw-cli create-node adapter "{ factory.name=support.null-audio-sink node.name=$name media.class=Audio/Sink object.linger=true audio.position=[ $pos ] }" >/dev/null 2>&1; then
      log "utworzono sink $name przez pw-cli"
      return 0
    fi
  fi
  log "OSTRZEŻENIE: nie udało się utworzyć sinka $name — dźwięk z tego trybu nie zadziała"
  return 0
}

ensure_sunshine_sinks() {
  have pactl || { log "brak pactl (zainstaluj pulseaudio-utils / libpulse) — pomijam sinki"; return 0; }
  # Tryb --sinks-only (prep-cmd, ExecStartPre): standardowe położenie socketa
  if [ -z "${PULSE_SERVER:-}" ] && [ -S "$RUNDIR/pulse/native" ]; then
    export PULSE_SERVER="unix:$RUNDIR/pulse/native"
  fi
  if ! wait_audio_server; then
    log "serwer audio nie odpowiada (PULSE_SERVER=${PULSE_SERVER:-<domyślny>})"
    return 0
  fi
  # Jawne mapy kanałów: forma "5.1"/"7.1" odrzucana jest przez
  # pipewire-pulse ("Invalid argument"), pełna lista działa wszędzie.
  ensure_sunshine_sink sink-sunshine-stereo       2 "front-left,front-right" "FL FR"
  ensure_sunshine_sink sink-sunshine-surround51   6 "front-left,front-right,front-center,lfe,rear-left,rear-right" "FL FR FC LFE RL RR"
  ensure_sunshine_sink sink-sunshine-surround71   8 "front-left,front-right,front-center,lfe,rear-left,rear-right,side-left,side-right" "FL FR FC LFE RL RR SL SR"
  # Domyślny sink sesji = stereo Sunshine: aplikacje pulpitu grają wprost
  # do przechwytywanego monitora (dawniej robił to sink virtual_speaker).
  pactl set-default-sink sink-sunshine-stereo >/dev/null 2>&1 || true
}

if [ "$SINKS_ONLY" -eq 0 ]; then
  start_dbus
  start_pipewire_stack || true
fi
ensure_sunshine_sinks
exit 0
