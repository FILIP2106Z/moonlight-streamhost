#!/usr/bin/env bash
# =============================================================================
#  bootstrap-streamhost.sh — uniwersalny host streamingu (Moonlight/Sunshine)
# =============================================================================
#  Cel:  na świeżej VM/PC (NVIDIA / AMD / Intel, Ubuntu/Debian/Fedora/Arch)
#        postawić: Xorg headless -> Sunshine (NVENC/VAAPI) -> Tailscale -> Moonlight
#
#  Użycie:
#    sudo bash bootstrap-streamhost.sh                     # pełny setup
#    sudo bash bootstrap-streamhost.sh --with-xonotic      # + darmowa gra testowa
#    sudo TS_AUTHKEY=tskey-auth-xxx bash bootstrap-streamhost.sh   # bez przeglądarki
#    sudo bash bootstrap-streamhost.sh --skip-driver       # gdy driver już jest
#    sudo bash bootstrap-streamhost.sh --no-opencode       # bez agenta OpenCode
#    sudo bash bootstrap-streamhost.sh --with-benchmarks   # + GravityMark (Vulkan RT)
#
#  Idempotentny: można uruchamiać wielokrotnie, nie psuje istniejącej konfiguracji.
#  Wymaga roota. Nie rusza firewalla/rountingu (żadnego exit-node — AUP).
# =============================================================================
set -Eeuo pipefail

SUNSHINE_PINNED="2025.122.141614"            # ostatnia wersja pod CUDA 12.x (driver < 580)
SUNSHINE_MIN_DRIVER_FOR_LATEST=580
STATE_DIR="/var/lib/streamhost"
LOG="/var/log/streamhost-bootstrap.log"
WITH_XONOTIC=0
WITH_OPENCODE=1
WITH_BENCH=0
SKIP_DRIVER=0

for a in "$@"; do
  case "$a" in
    --with-xonotic) WITH_XONOTIC=1 ;;
    --no-opencode)  WITH_OPENCODE=0 ;;
    --with-benchmarks) WITH_BENCH=1 ;;
    --skip-driver)  SKIP_DRIVER=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Nieznany argument: $a"; exit 1 ;;
  esac
done

mkdir -p "$STATE_DIR"
touch "$LOG"
exec > >(tee -a "$LOG") 2>&1

log()  { printf '\n\033[1;36m[%s] %s\033[0m\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[UWAGA] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[BŁĄD] %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "przerwano w linii $LINENO"' ERR

[ "$(id -u)" -eq 0 ] || die "uruchom jako root (sudo)"

# -----------------------------------------------------------------------------
log "1/10 Detekcja środowiska"
# -----------------------------------------------------------------------------
. /etc/os-release
DISTRO_ID="${ID:-unknown}"; DISTRO_VER="${VERSION_ID:-0}"; DISTRO_LIKE="${ID_LIKE:-}"
case " $DISTRO_ID $DISTRO_LIKE " in
  *debian*|*ubuntu*) FAMILY=apt ;;
  *fedora*|*rhel*|*centos*) FAMILY=dnf ;;
  *arch*) FAMILY=pacman ;;
  *) die "nieobsługiwana dystrybucja: $DISTRO_ID (obsługiwane: debian/ubuntu, fedora/rhel, arch)" ;;
esac
echo "dystrybucja : $PRETTY_NAME (rodzina: $FAMILY)"
echo "kernel      : $(uname -r)"
echo "wirtualizacja: $(systemd-detect-virt 2>/dev/null || echo none)"

GPU_LINE="$(lspci -nn 2>/dev/null | grep -Ei 'vga|3d|display' | head -1 || true)"
echo "GPU lspci   : ${GPU_LINE:-brak}"
GPU_VENDOR="none"
grep -qi nvidia <<<"$GPU_LINE" && GPU_VENDOR=nvidia
grep -qiE 'amd|ati' <<<"$GPU_LINE" && GPU_VENDOR=amd
grep -qi intel <<<"$GPU_LINE" && GPU_VENDOR=intel
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
  GPU_VENDOR=nvidia
  DRV_VER="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)"
  GPU_NAME="$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)"
  echo "GPU         : $GPU_NAME (driver $DRV_VER)"
else
  DRV_VER=""; GPU_NAME=""
fi
[ "$GPU_VENDOR" = none ] && die "nie znaleziono GPU (VGA/3D) — to nie jest maszyna z GPU"
echo "wybrany backend GPU: $GPU_VENDOR"

# -----------------------------------------------------------------------------
log "2/10 Pakiety systemowe"
# -----------------------------------------------------------------------------
add_gm_apps() {
  # dopisuje wpisy GravityMark do apps.json (idempotentnie)
  [ -d /opt/gravitymark ] || return 0
  python3 - <<'PYJSON'
import json
p='/root/.config/sunshine/apps.json'
try:
    d=json.load(open(p))
except Exception:
    raise SystemExit(0)
names={a.get('name') for a in d.get('apps',[])}
gm=[
 {"name":"GravityMark RT (Vulkan)","cmd":"cd /opt/gravitymark && ./run_fullscreen_vk_rt.sh -fullscreen 1 -fps 1 -info 1 -sensors 1","image-path":"desktop.png"},
 {"name":"GravityMark RT 4K (okno 3840x2160)","cmd":"cd /opt/gravitymark && ./run_windowed_vk_rt.sh -width 3840 -height 2160 -fps 1 -info 1 -sensors 1","image-path":"desktop.png"},
 {"name":"GravityMark Benchmark RT (auto)","cmd":"cd /opt/gravitymark && ./run_fullscreen_vk_rt.sh -width 1920 -height 1080 -fps 1 -info 1 -sensors 1 -benchmark 1 -close 1 -count 1 -times /tmp/gm_times.csv","image-path":"desktop.png"},
]
for a in gm:
    if a['name'] not in names:
        d.setdefault('apps',[]).append(a)
json.dump(d,open(p,'w'),indent=2)
PYJSON
}

pkg_install() {
  case "$FAMILY" in
    apt)    DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    dnf)    dnf install -y -q "$@" ;;
    pacman) pacman -Sy --noconfirm --needed "$@" ;;
  esac
}

case "$FAMILY" in
  apt)    BASE_PKGS="xorg xinit x11-utils x11-xserver-utils mesa-utils ffmpeg openbox xterm dbus-x11 curl unzip python3 pciutils" ;;
  dnf)    BASE_PKGS="xorg-x11-server-Xorg xorg-x11-utils xorg-x11-server-utils mesa-demos ffmpeg openbox xterm dbus-tools curl unzip python3 pciutils" ;;
  pacman) BASE_PKGS="xorg-server xorg-xrandr xorg-xdpyinfo xorg-xsetroot mesa-utils ffmpeg openbox xterm dbus curl unzip python3 pciutils" ;;
esac
# shellcheck disable=SC2086
pkg_install $BASE_PKGS || warn "część pakietów bazowych nie zainstalowała się — sprawdź log"

# /dev/uinput: potrzebne do virtualnego pada/klawiatury Sunshine
if [ ! -e /dev/uinput ]; then
  log "brak /dev/uinput — ładuję moduł uinput"
  modprobe uinput 2>/dev/null || warn "modprobe uinput nie powiodło się (kernel bez modułu?)"
  echo uinput > /etc/modules-load.d/uinput.conf
fi
# /dev/net/tun: bez niego Tailscale nie stworzy interfejsu
if [ ! -e /dev/net/tun ]; then
  mkdir -p /dev/net; [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200; chmod 666 /dev/net/tun
fi

# -----------------------------------------------------------------------------
log "3/10 Sterownik GPU"
# -----------------------------------------------------------------------------
if [ "$GPU_VENDOR" = nvidia ] && [ "$SKIP_DRIVER" -eq 0 ]; then
  if [ -z "$DRV_VER" ]; then
    warn "brak działającego sterownika NVIDIA — instaluję i planuję wznowienie po reboocie"
    case "$FAMILY" in
      apt)
        # ubuntu-drivers wybiera rekomendowany driver dla tej karty
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ubuntu-drivers-common || true
        ubuntu-drivers install || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nvidia-driver-570-open || true
        ;;
      dnf)    dnf install -y -q akmod-nvidia xorg-x11-drv-nvidia-cuda || true ;;
      pacman) pacman -S --noconfirm --needed nvidia nvidia-utils || true ;;
    esac
    # oneshot: po restarcie dokończy bootstrap automatycznie
    cat > /etc/systemd/system/streamhost-resume.service <<EOF
[Unit]
Description=Wznowienie bootstrapu streamhosta po instalacji sterownika
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $0 --skip-driver ${WITH_XONOTIC:+--with-xonotic}
ExecStartPost=/bin/systemctl disable streamhost-resume.service

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable streamhost-resume.service
    warn "ZRÓB REBOOT: 'systemctl reboot'. Po starcie setup dokończy się sam."
    exit 0
  fi
else
  echo "pomijam instalację sterownika (--skip-driver lub nie-NVIDIA)"
fi

# -----------------------------------------------------------------------------
log "4/10 Xorg headless"
# -----------------------------------------------------------------------------
XORG_CONF=/etc/X11/xorg.conf
mkdir -p /etc/X11
if [ "$GPU_VENDOR" = nvidia ]; then
  # nvidia-smi zwraca np. 00000000:00:06.0 -> Xorg chce PCI:0:6:0
  RAW_BUS="$(nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader | head -1)"
  IFS=':.' read -r _dom _bus _dev _func <<< "$RAW_BUS"
  BUSID="PCI:$((16#${_bus:-0})):$((16#${_dev:-0})):$((16#${_func:-0}))"
  echo "BusID NVIDIA: $BUSID"
  cat > "$XORG_CONF" <<EOF
# Wygenerowane przez bootstrap-streamhost.sh — headless X na NVIDIA
Section "ServerLayout"
    Identifier     "Layout0"
    Screen      0  "Screen0"
EndSection

Section "Device"
    Identifier     "Device0"
    Driver         "nvidia"
    VendorName     "NVIDIA Corporation"
    BusID          "$BUSID"
    Option         "AllowEmptyInitialConfiguration" "true"
    Option         "ConnectedMonitor" "DFP-0"
    Option         "UseEDID" "false"
    Option         "ModeValidation" "NoDFPNativeResolutionCheck,NoVirtualSizeCheck,NoMaxPClkCheck,AllowNonEdidModes"
    Option         "HardDPMS" "false"
EndSection

Section "Monitor"
    Identifier     "Monitor0"
    HorizSync       30.0 - 110.0
    VertRefresh     50.0 - 75.0
    Option         "DPMS" "false"
EndSection

Section "Screen"
    Identifier     "Screen0"
    Device         "Device0"
    Monitor        "Monitor0"
    DefaultDepth    24
    SubSection     "Display"
        Depth       24
        Modes       "1920x1080"
        Virtual     1920 1080
    EndSubSection
EndSection
EOF
else
  warn "AMD/Intel: konfiguruję Xorg 'modesetting' (best-effort — headless może wymagać dummy plug/EDID)"
  cat > "$XORG_CONF" <<'EOF'
# Wygenerowane przez bootstrap-streamhost.sh — headless X (modesetting)
Section "ServerLayout"
    Identifier     "Layout0"
    Screen      0  "Screen0"
EndSection

Section "Device"
    Identifier     "Device0"
    Driver         "modesetting"
    Option         "AccelMethod" "glamor"
    Option         "DRI" "3"
EndSection

Section "Monitor"
    Identifier     "Monitor0"
    HorizSync       30.0 - 110.0
    VertRefresh     50.0 - 75.0
EndSection

Section "Screen"
    Identifier     "Screen0"
    Device         "Device0"
    Monitor        "Monitor0"
    DefaultDepth    24
    SubSection     "Display"
        Depth       24
        Modes       "1920x1080"
    EndSubSection
EndSection
EOF
fi

cat > /etc/systemd/system/xorg-headless.service <<'EOF'
[Unit]
Description=Xorg headless (:0)
After=systemd-udev-settle.service
Before=sunshine.service

[Service]
Type=simple
ExecStart=/usr/lib/xorg/Xorg :0 -config /etc/X11/xorg.conf -logfile /var/log/Xorg.0.log -nolisten tcp
Restart=always
RestartSec=2
KillMode=process

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/openbox.service <<'EOF'
[Unit]
Description=Openbox WM na :0
After=xorg-headless.service
Requires=xorg-headless.service

[Service]
Type=simple
Environment=DISPLAY=:0
ExecStartPre=/usr/bin/xsetroot -solid #1b1b24
ExecStart=/usr/bin/openbox
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

# start Xorg już teraz: kolejne etapy pytają serwer X o złącze i tryby
systemctl daemon-reload
systemctl enable --now xorg-headless.service openbox.service
sleep 4
DISPLAY=:0 xdpyinfo >/dev/null 2>&1 || warn "Xorg jeszcze nie odpowiada — sprawdzę ponownie na końcu"

# -----------------------------------------------------------------------------
log "5/10 Dźwięk (wirtualny sink = źródło przechwytywane przez Sunshine)"
# -----------------------------------------------------------------------------
AUDIO_SERVICE=""
if command -v pactl >/dev/null 2>&1 && pactl info >/dev/null 2>&1; then
  # działa już serwer (pipewire-pulse albo pulseaudio w sesji)
  log "wykryto działający serwer audio — dodaję wirtualny sink do niego"
  pactl load-module module-null-sink sink_name=virtual_speaker \
        sink_properties=device.description=VirtualSpeaker format=s16le rate=48000 channels=2 || true
  pactl set-default-sink virtual_speaker || true
  mkdir -p /root/.config/pulse
  cat > /root/.config/pulse/default.pa <<'EOF'
.include /etc/pulse/default.pa
load-module module-null-sink sink_name=virtual_speaker sink_properties=device.description=VirtualSpeaker format=s16le rate=48000 channels=2
set-default-sink virtual_speaker
EOF
else
  case "$FAMILY" in
    apt)    pkg_install pulseaudio pulseaudio-utils ;;
    dnf)    pkg_install pulseaudio pulseaudio-utils ;;
    pacman) pkg_install pulseaudio pulseaudio-utils ;;
  esac
  grep -q 'virtual_speaker' /etc/pulse/system.pa 2>/dev/null || cat >> /etc/pulse/system.pa <<'EOF'

### streaming: wirtualny głośnik (monitor = źródło dla Sunshine)
load-module module-null-sink sink_name=virtual_speaker sink_properties=device.description=VirtualSpeaker format=s16le rate=48000 channels=2
set-default-sink virtual_speaker
EOF
  sed -i 's/^load-module module-native-protocol-unix.*$/load-module module-native-protocol-unix auth-anonymous=1/' /etc/pulse/system.pa
  cat > /etc/systemd/system/pulseaudio-system.service <<'EOF'
[Unit]
Description=PulseAudio (system mode, wirtualny sink)
After=sound.target

[Service]
Type=notify
ExecStart=/usr/bin/pulseaudio --system --disallow-exit --disable-shm=yes --daemonize=no
Restart=always
RestartSec=3
RuntimeDirectory=pulse

[Install]
WantedBy=multi-user.target
EOF
  AUDIO_SERVICE="pulseaudio-system.service"
fi

# -----------------------------------------------------------------------------
log "6/10 Sunshine (wersja dobrana do sterownika)"
# -----------------------------------------------------------------------------
DEB_CODENAME="ubuntu24.04"
case "$DISTRO_ID:$DISTRO_VER" in
  ubuntu:22*) DEB_CODENAME="ubuntu22.04" ;;
  ubuntu:24*) DEB_CODENAME="ubuntu24.04" ;;
  ubuntu:26*) DEB_CODENAME="ubuntu26.04" ;;
  debian:13*) DEB_CODENAME="debiantrixie" ;;
esac

install_sunshine_version() {
  local tag="$1" url=""
  case "$FAMILY" in
    apt) url="$(curl -s --max-time 25 "https://api.github.com/repos/SunshineStream/Sunshine/releases/tags/$tag" \
          | grep -oE 'https://[^"]*'$DEB_CODENAME'_amd64\.deb' | head -1)" ;;
  esac
  # starsze tagi miały inną nazwę assetu
  [ -z "$url" ] && url="https://github.com/SunshineStream/Sunshine/releases/download/$tag/sunshine-${DEB_CODENAME}-amd64.deb"
  log "pobieram Sunshine $tag: $url"
  case "$FAMILY" in
    apt) curl -sSL --max-time 420 -o /tmp/sunshine.deb "$url" &&
         DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --allow-downgrades /tmp/sunshine.deb ;;
    *)   warn "dla $FAMILY brak oficjalnego pakietu Sunshine — zbuduj ze źródeł lub użyj AppImage"
         return 1 ;;
  esac
}

if command -v sunshine >/dev/null 2>&1; then
  echo "Sunshine już zainstalowany: $(sunshine --version 2>&1 | grep -i 'version' | tail -1)"
else
  DRV_MAJOR="${DRV_VER%%.*}"; DRV_MAJOR="${DRV_MAJOR:-0}"
  if [ "$GPU_VENDOR" = nvidia ] && [ "$DRV_MAJOR" -lt "$SUNSHINE_MIN_DRIVER_FOR_LATEST" ]; then
    warn "driver $DRV_VER < $SUNSHINE_MIN_DRIVER_FOR_LATEST -> pinuję Sunshine $SUNSHINE_PINNED (CUDA 12),"
    warn "bo najnowszy wymaga CUDA 13 i kończy się: cudaErrorInsufficientDriver -> fallback libx264"
    install_sunshine_version "$SUNSHINE_PINNED" || die "instalacja Sunshine nie powiodła się"
  else
    LATEST="$(curl -s --max-time 25 https://api.github.com/repos/SunshineStream/Sunshine/releases/latest \
              | grep -oE '"tag_name": *"[^"]+"' | cut -d'"' -f4)"
    install_sunshine_version "${LATEST:-$SUNSHINE_PINNED}" || install_sunshine_version "$SUNSHINE_PINNED" || die "instalacja Sunshine nie powiodła się"
  fi
fi

# konfiguracja: wybór enkodera zależnie od GPU
case "$GPU_VENDOR" in
  nvidia) ENCODER="nvenc" ;;
  amd|intel) ENCODER="vaapi" ;;
  *) ENCODER="" ;;
esac
mkdir -p /root/.config/sunshine
cat > /root/.config/sunshine/sunshine.conf <<EOF
# Sunshine — generowane przez bootstrap-streamhost.sh
address_family = ipv4
port = 47989
origin_web_ui_allowed = wan
channels = 1
${ENCODER:+encoder = $ENCODER}
fps = 60
min_fps_factor = 1
EOF

# aplikacje dostępne w Moonlight
CONNECTOR="$(DISPLAY=:0 xrandr 2>/dev/null | awk '/ connected/{print $1; exit}')"
CONNECTOR="${CONNECTOR:-DP-0}"
# apps.json tworzymy tylko raz — kolejne uruchomienia nie nadpisują Twoich wpisów
if [ ! -f /root/.config/sunshine/apps.json ]; then
cat > /root/.config/sunshine/apps.json <<EOF
{
  "env": { "PATH": "\$(PATH):\$(HOME)/.local/bin" },
  "apps": [
    { "name": "Desktop", "image-path": "desktop.png" },
    { "name": "Terminal", "cmd": "xterm -geometry 120x35 -fa Monospace -fs 12", "image-path": "desktop.png" },
    { "name": "Low Res Desktop", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "xrandr --output $CONNECTOR --mode 1280x720", "undo": "xrandr --output $CONNECTOR --mode 1920x1080" }] },
    { "name": "Test Pattern (1080p60)", "cmd": "ffplay -f lavfi -i testsrc2=size=1920x1080:rate=60 -fs", "image-path": "desktop.png" },
    { "name": "Xonotic", "cmd": "cd /root/Xonotic && ./xonotic-linux64-sdl +r_fullscreen 1 +vid_width 1920 +vid_height 1080 +vid_vsync 0", "image-path": "desktop.png" },
    { "name": "Steam Big Picture", "detached": ["setsid steam steam://open/bigpicture"], "image-path": "steam.png" }
  ]
}
EOF
fi
add_gm_apps   # dopisz GravityMark, jeśli jest zainstalowany

cat > /etc/systemd/system/sunshine.service <<EOF
[Unit]
Description=Sunshine game stream host
After=xorg-headless.service openbox.service ${AUDIO_SERVICE} network-online.target
Requires=xorg-headless.service
Wants=network-online.target

[Service]
Type=simple
Environment=DISPLAY=:0
Environment=XDG_RUNTIME_DIR=/run/user/0
Environment=PULSE_SERVER=unix:/run/pulse/native
Environment=PULSE_COOKIE=/dev/null
ExecStartPre=/bin/mkdir -p /run/user/0
ExecStartPre=/bin/chmod 700 /run/user/0
ExecStartPre=/bin/sh -c 'until [ -e /tmp/.X11-unix/X0 ]; do sleep 0.3; done'
ExecStart=/usr/bin/dbus-run-session -- /usr/bin/sunshine
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

# -----------------------------------------------------------------------------
log "7/10 Uprawnienia /dev/uinput"
# -----------------------------------------------------------------------------
if [ -f /usr/lib/udev/rules.d/60-sunshine.rules ] || [ -f /etc/udev/rules.d/60-sunshine.rules ]; then
  udevadm control --reload-rules 2>/dev/null || true
  udevadm trigger --subsystem-match=misc 2>/dev/null || true
else
  cat > /etc/udev/rules.d/60-uinput-streaming.rules <<'EOF'
KERNEL=="uinput", SUBSYSTEM=="misc", OPTIONS+="static_node=uinput", GROUP="input", MODE="0660", TAG+="uaccess"
KERNEL=="uhid", GROUP="input", MODE="0660", TAG+="uaccess"
EOF
  udevadm control --reload-rules 2>/dev/null || true
  udevadm trigger 2>/dev/null || true
fi
ls -l /dev/uinput

# -----------------------------------------------------------------------------
log "8/11 Narzędzia: OpenCode (agent AI) + opcjonalnie GravityMark (RT)"
# -----------------------------------------------------------------------------
if [ "$WITH_OPENCODE" -eq 1 ]; then
  OC_BIN=/root/.opencode/bin/opencode
  if [ ! -x "$OC_BIN" ]; then
    # oficjalny instalator: binarka do ~/.opencode/bin, bez modyfikacji rc (robimy symlink)
    HOME=/root curl -fsSL --max-time 300 https://opencode.ai/install \
      | HOME=/root bash -s -- --no-modify-path >/dev/null
    chown -R root:root /root/.opencode 2>/dev/null || true
  fi
  ln -sf "$OC_BIN" /usr/local/bin/opencode
  # PATH dla innych powłok/użytkowników
  cat > /etc/profile.d/opencode.sh <<'EOP'
export PATH="$PATH:/root/.opencode/bin"
EOP
  echo "OpenCode: $(opencode --version 2>/dev/null || echo 'brak w PATH')"
  echo "Logowanie: 'opencode auth login' (albo zmienne ANTHROPIC_API_KEY / OPENAI_API_KEY)"
else
  echo "pomijam OpenCode (--no-opencode)"
fi

# opcjonalny benchmark z ray tracingiem (Vulkan RT, natywny Linux)
if [ "$WITH_BENCH" -eq 1 ] && [ ! -x /opt/gravitymark/bin/GravityMark.x64 ]; then
  echo "pobieram GravityMark (~190 MB, licencja darmowa do użytku prywatnego)"
  if curl -sSL --max-time 900 -o /tmp/gravitymark.run https://tellusim.com/download/GravityMark_1.89.run; then
    mkdir -p /opt/gravitymark
    # instalator pyta o EULA; bez 'y' na stdin zapętla się w nieskończoność
    printf 'y\ny\n' | sh /tmp/gravitymark.run --target /opt/gravitymark --nox11 --noexec \
      > /tmp/gravitymark-install.log 2>&1 || warn "instalacja GravityMark nie powiodła się"
    rm -f /tmp/gravitymark.run
    chmod +x /opt/gravitymark/run_*.sh /opt/gravitymark/bin/* 2>/dev/null || true
    add_gm_apps
    echo "GravityMark: $(du -sh /opt/gravitymark 2>/dev/null | cut -f1) w /opt/gravitymark"
  else
    warn "nie udało się pobrać GravityMark — pomijam"
  fi
fi

# -----------------------------------------------------------------------------
log "9/11 Tailscale"
# -----------------------------------------------------------------------------
if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL --max-time 180 https://tailscale.com/install.sh | sh
fi
systemctl enable --now tailscaled
if ! tailscale status >/dev/null 2>&1; then
  if [ -n "${TS_AUTHKEY:-}" ]; then
    tailscale up --authkey "$TS_AUTHKEY" --accept-dns=false --hostname "${TS_HOSTNAME:-gpu-stream}" --timeout 60s
  else
    warn "Tailscale nie jest zalogowany. Uruchom:"
    warn "  tailscale up --accept-dns=false --hostname ${TS_HOSTNAME:-gpu-stream}"
    tailscale up --accept-dns=false --hostname "${TS_HOSTNAME:-gpu-stream}" 2>&1 | head -5 || true
  fi
fi
echo "NIE używaj --advertise-exit-node (AUP dostawcy + niepotrzebne)."

# -----------------------------------------------------------------------------
log "10/11 Start usług"
# -----------------------------------------------------------------------------
systemctl daemon-reload
systemctl enable --now xorg-headless.service openbox.service
if [ -n "$AUDIO_SERVICE" ]; then systemctl enable --now "$AUDIO_SERVICE"; fi
systemctl enable --now sunshine.service
sleep 5
systemctl is-active xorg-headless openbox sunshine || true
if [ -n "$AUDIO_SERVICE" ]; then systemctl is-active "$AUDIO_SERVICE" || true; fi

# -----------------------------------------------------------------------------
log "11/11 Weryfikacja + kredencjale"
# -----------------------------------------------------------------------------
DISPLAY=:0 xdpyinfo | grep -E 'dimensions|depth of root' || warn "X nie odpowiada — sprawdź /var/log/Xorg.0.log"
DISPLAY=:0 glxinfo -B 2>/dev/null | grep -E 'OpenGL renderer|OpenGL version' || warn "brak akceleracji GL"
ss -tlnp 2>/dev/null | grep -E '4798|4799' | awk '{print "listen:", $4}'
tailscale ip -4 2>/dev/null || true
command -v opencode >/dev/null 2>&1 && echo "opencode: $(opencode --version 2>/dev/null)"

if [ ! -f /root/.config/sunshine/sunshine_state.json ]; then
  WEBUI_USER="${WEBUI_USER:-admin}"
  WEBUI_PASS="${WEBUI_PASS:-$(head -c9 /dev/urandom | base64 | tr -d '/+=')}"
  DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/0 sunshine --creds "$WEBUI_USER" "$WEBUI_PASS" || true
  echo "$WEBUI_PASS" > /root/.sunshine_webui_pass
  echo "Web UI: https://<tailscale-ip>:47990  user=$WEBUI_USER pass=$WEBUI_PASS"
fi

if [ "$GPU_VENDOR" = nvidia ]; then
  log "test NVENC (10 s, 1080p60)"
  if ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=60 -t 10 \
       -c:v h264_nvenc -preset p4 -b:v 20M -y /tmp/nvenc-selftest.mp4; then
    echo "NVENC: OK ($(du -h /tmp/nvenc-selftest.mp4 | cut -f1))"
  else
    warn "NVENC nie działa — sprawdź czy driver nie jest za stary dla tej wersji Sunshine"
  fi
fi

if [ "$WITH_XONOTIC" -eq 1 ] && [ ! -d /root/Xonotic ]; then
  log "Xonotic (darmowa gra do testu 1080p60)"
  curl -sL --max-time 900 -o /root/xonotic.zip https://dl.xonotic.org/xonotic-0.8.6.zip && \
    unzip -q /root/xonotic.zip -d /root && rm -f /root/xonotic.zip
fi

log "GOTOWE"
cat <<'EOT'

Parowanie klienta:
  1) Moonlight -> Add PC -> <tailscale-ip-host>  (PIN pojawi się w Moonlight)
  2) na hoście:
     curl -sk -u admin:$(cat /root/.sunshine_webui_pass) -X POST https://127.0.0.1:47990/api/pin \
          -H 'Content-Type: application/json' -d '{"pin":"1234","name":"klient"}'
  3) w Moonlight: 1920x1080, 60 FPS, 20 Mbps

OpenCode (agent AI):
  opencode              # uruchom w katalogu projektu
  opencode auth login   # jednorazowe logowanie do providera modeli

Pamiętaj: to VM płatna za godzinę — po testach ZTERMINUJ instancję.
EOT
