#!/usr/bin/env bash
# =============================================================================
#  bootstrap.sh — uniwersalny host streamingu (Moonlight/Sunshine)
# =============================================================================
#  Cel: postawić na maszynie z GPU (VM / bare metal / kontener) środowisko
#       Xorg headless -> Sunshine (NVENC/VAAPI) -> Tailscale -> Moonlight.
#
#  Użycie:
#    sudo bash bootstrap.sh                    # pełny setup (auto-detekcja)
#    sudo bash bootstrap.sh --check            # pokaż plan, nic nie zmieniaj
#    sudo bash bootstrap.sh --with-xonotic     # + darmowa gra testowa
#    sudo bash bootstrap.sh --with-benchmarks  # + GravityMark (Vulkan RT)
#    sudo bash bootstrap.sh --no-opencode      # bez agenta AI
#    sudo bash bootstrap.sh --skip-driver      # nie ruszaj sterownika GPU
#    sudo TS_AUTHKEY=tskey-auth-xxx bash bootstrap.sh   # Tailscale bez przeglądarki
#    sudo bash bootstrap.sh --fps 120 --resolution 1920x1080
#
#  Dystrybucje: Ubuntu, Debian, Fedora, Arch, openSUSE (apt/dnf/pacman/zypper).
#  Środowiska: VM, bare metal, kontener Docker/LXC (best-effort, patrz --check).
#
#  Idempotentny: można uruchamiać wielokrotnie, nie psuje istniejącej konfiguracji.
#  Nie rusza firewalla ani routingu (żadnego exit-node — AUP).
# =============================================================================
set -Eeuo pipefail

SUNSHINE_PIN_TAG="v2025.122.141614"    # ostatni release z CUDA 12.x (driver < 580)
SUNSHINE_PIN_DRIVER=580
STATE_DIR="/var/lib/streamhost"
CACHE_DIR="$STATE_DIR/cache"
LOG="/var/log/streamhost-bootstrap.log"

WITH_XONOTIC=0
WITH_OPENCODE=1
WITH_BENCH=0
SKIP_DRIVER=0
CHECK=0
WANT_HDR=0
TARGET_FPS=""
RESOLUTION=""
PROFILE=auto

for a in "$@"; do
  case "$a" in
    --with-xonotic)    WITH_XONOTIC=1 ;;
    --no-opencode)     WITH_OPENCODE=0 ;;
    --with-benchmarks) WITH_BENCH=1 ;;
    --skip-driver)     SKIP_DRIVER=1 ;;
    --check|--dry-run) CHECK=1 ;;
    --hdr)             WANT_HDR=1 ;;
    --fps)             shift; TARGET_FPS="${1:-}" ;;
    --fps=*)           TARGET_FPS="${a#*=}" ;;
    --resolution)      shift; RESOLUTION="${1:-}" ;;
    --resolution=*)    RESOLUTION="${a#*=}" ;;
    --profile=*)       PROFILE="${a#*=}" ;;
    -h|--help)         sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "Nieznany argument: $a (użyj --help)"; exit 1 ;;
  esac
done

log()  { printf '\n\033[1;36m[%s] %s\033[0m\n' "$(date +%H:%M:%S)" "$*"; }
info() { printf '      %s\n' "$*"; }
warn() { printf '\033[1;33m[UWAGA] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[BŁĄD] %s\033[0m\n' "$*" >&2; exit 1; }

# Logowanie do pliku tylko jako root (w --check nie dotykamy systemu)
if [ "$(id -u)" -eq 0 ] && [ "$CHECK" -eq 0 ]; then
  mkdir -p "$STATE_DIR" "$CACHE_DIR"
  touch "$LOG"
  exec > >(tee -a "$LOG") 2>&1
  trap 'die "przerwano w linii $LINENO"' ERR
fi

have() { command -v "$1" >/dev/null 2>&1; }

# =============================================================================
#  1/11 Detekcja środowiska (dystrybucja, wirtualizacja, kontener, GPU)
# =============================================================================
log "1/11 Detekcja środowiska"

[ -r /etc/os-release ] || die "brak /etc/os-release — nie umiem rozpoznać systemu"
. /etc/os-release
DISTRO_ID="${ID:-unknown}"
DISTRO_VER="${VERSION_ID:-0}"
DISTRO_LIKE="${ID_LIKE:-}"
ARCH="$(uname -m)"

case " $DISTRO_ID $DISTRO_LIKE " in
  *debian*|*ubuntu*)                FAMILY=apt ;;
  *fedora*|*rhel*|*centos*|*rocky*) FAMILY=dnf ;;
  *arch*|*manjaro*|*endeavour*)     FAMILY=pacman ;;
  *opensuse*|*suse*|*sles*)         FAMILY=zypper ;;
  *) die "nieobsługiwana dystrybucja: $DISTRO_ID (obsługiwane: ubuntu/debian, fedora, arch, opensuse)" ;;
esac

# Wirtualizacja / kontener
VIRT="$(systemd-detect-virt 2>/dev/null || echo none)"
CONTAINER=none
[ -f /.dockerenv ] && CONTAINER=docker
[ -f /run/.containerenv ] && CONTAINER=podman
grep -qaE 'docker|lxc|kubepods|containerd' /proc/1/cgroup 2>/dev/null && [ "$CONTAINER" = none ] && CONTAINER=other
[ "$VIRT" = lxc ] && CONTAINER=lxc
[ "$VIRT" = docker ] && CONTAINER=docker

# systemd jest w PID 1? (w kontenerach często nie ma)
HAS_SYSTEMD=0
if [ -d /run/systemd/system ] && have systemctl; then HAS_SYSTEMD=1; fi

# Urządzenia, bez których część funkcji nie działa
DEV_UINPUT=0; [ -e /dev/uinput ] && DEV_UINPUT=1
DEV_TUN=0;    [ -e /dev/net/tun ] && DEV_TUN=1
DEV_DRI=0;    ls /dev/dri/renderD* >/dev/null 2>&1 && DEV_DRI=1

DISTRO_MAJOR="${DISTRO_VER%%.*}"

# GPU: preferuj kartę dyskretną (3D controller / NVIDIA), nie pierwszą z brzegu
GPU_VENDOR=none
GPU_NAME=""
DRV_VER=""
if have nvidia-smi && nvidia-smi -L >/dev/null 2>&1; then
  GPU_VENDOR=nvidia
  DRV_VER="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)"
  GPU_NAME="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)"
else
  ALL_GPU="$(lspci -nn 2>/dev/null | grep -Ei 'vga|3d|display' || true)"
  if   grep -qi nvidia <<<"$ALL_GPU"; then GPU_VENDOR=nvidia
  elif grep -qiE 'amd|ati' <<<"$ALL_GPU"; then GPU_VENDOR=amd
  elif grep -qi intel <<<"$ALL_GPU"; then GPU_VENDOR=intel
  fi
fi
DRV_MAJOR="${DRV_VER%%.*}"; DRV_MAJOR="${DRV_MAJOR:-0}"

# Profil pracy
if [ "$PROFILE" = auto ]; then
  if [ "$CONTAINER" != none ]; then PROFILE=container
  elif [ "$VIRT" != none ]; then  PROFILE=cloud-vm
  else                            PROFILE=bare-metal
  fi
fi

# Port wyjścia: X11 headless (dziś) albo Wayland (plan: Hyprland/sway)
DISPLAY_MODE=xorg
[ "$PROFILE" = container ] && [ "$DEV_DRI" -eq 1 ] && DISPLAY_MODE=xorg

CODENAME=""
case "$FAMILY:$DISTRO_ID:$DISTRO_VER" in
  apt:ubuntu:*)     CODENAME="ubuntu${DISTRO_VER}" ;;
  apt:debian:12*)   CODENAME=bookworm ;;
  apt:debian:*)     CODENAME=trixie ;;
esac
[ "$FAMILY" = apt ] && [ -z "$CODENAME" ] && CODENAME=ubuntu24.04

SUSE_FLAVOR=""
if [ "$FAMILY" = zypper ]; then
  case "$DISTRO_ID" in
    *tumbleweed*) SUSE_FLAVOR=tw ;;
    *)            SUSE_FLAVOR="lp${DISTRO_MAJOR}" ;;
  esac
fi

case "$GPU_VENDOR" in
  nvidia)          ENCODER=nvenc ;;
  amd|intel)       ENCODER=vaapi ;;
  *)               ENCODER="" ;;
esac

info "dystrybucja : ${PRETTY_NAME:-$DISTRO_ID $DISTRO_VER} (rodzina: $FAMILY, arch: $ARCH)"
info "środowisko  : $PROFILE (wirtualizacja: $VIRT, kontener: $CONTAINER, systemd: $([ $HAS_SYSTEMD -eq 1 ] && echo tak || echo NIE))"
info "GPU         : ${GPU_NAME:-$GPU_VENDOR}${DRV_VER:+ (driver $DRV_VER)}"
info "urządzenia  : uinput=$DEV_UINPUT tun=$DEV_TUN dri=$DEV_DRI"

# =============================================================================
#  Rozwiązywanie assetu Sunshine (deb / rpm / pkg / AppImage)
# =============================================================================
# Wynik: SUNSHINE_KIND (deb|rpm|pkg|appimage), SUNSHINE_URL, SUNSHINE_TAG
sunshine_resolve() {
  local out
  out="$(SUNSHINE_FAMILY="$FAMILY" SUNSHINE_CODENAME="$CODENAME" \
         SUNSHINE_FEDORA="$DISTRO_MAJOR" SUNSHINE_SUSE="$SUSE_FLAVOR" \
         SUNSHINE_ARCH="$ARCH" SUNSHINE_DRV_MAJOR="$DRV_MAJOR" \
         SUNSHINE_CACHE="$CACHE_DIR" \
         GH_TOKEN_FILE="${GH_TOKEN_FILE:-/root/.config/streamhost/github_token}" \
         SUNSHINE_PIN_TAG="$SUNSHINE_PIN_TAG" SUNSHINE_PIN_DRIVER="$SUNSHINE_PIN_DRIVER" \
         python3 - <<'PY' 2>/dev/null
import json, os, pathlib, re, sys, time, urllib.request

fam   = os.environ.get("SUNSHINE_FAMILY", "apt")
code  = os.environ.get("SUNSHINE_CODENAME", "")
fed   = os.environ.get("SUNSHINE_FEDORA", "")
suse  = os.environ.get("SUNSHINE_SUSE", "")
arch  = os.environ.get("SUNSHINE_ARCH", "x86_64")
drv   = int(os.environ.get("SUNSHINE_DRV_MAJOR") or 0)
cache = pathlib.Path(os.environ.get("SUNSHINE_CACHE") or "/tmp")
cache.mkdir(parents=True, exist_ok=True)

PIN = os.environ.get("SUNSHINE_PIN_TAG", "v2025.122.141614")
MIN_DRV = int(os.environ.get("SUNSHINE_PIN_DRIVER") or 580)
# Debian 12 nie ma deba w najnowszych release'ach (tylko bookworm w starym)
pin = (drv > 0 and drv < MIN_DRV) or (fam == "apt" and code == "bookworm")
tag = PIN if pin else None

tok_file = os.environ.get("GH_TOKEN_FILE") or ""
tok = ""
if tok_file and os.path.exists(tok_file):
    tok = open(tok_file).read().strip()

def fetch(url):
    req = urllib.request.Request(url, headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "streamhost-bootstrap",
    })
    if tok:
        req.add_header("Authorization", "Bearer " + tok)
    with urllib.request.urlopen(req, timeout=25) as r:
        return json.load(r)

def release():
    key = tag or "latest"
    p = cache / f"sunshine-release-{key}.json"
    if p.exists() and time.time() - p.stat().st_mtime < 86400:
        try:
            return json.loads(p.read_text())
        except Exception:
            pass
    url = ("https://api.github.com/repos/SunshineStream/Sunshine/releases/tags/" + tag
           if tag else "https://api.github.com/repos/SunshineStream/Sunshine/releases/latest")
    d = fetch(url)
    try:
        p.write_text(json.dumps(d))
    except Exception:
        pass
    return d

try:
    d = release()
except Exception as e:
    print("ERR|nie udało się odczytać release: %s" % e, file=sys.stderr)
    sys.exit(1)

assets = d.get("assets", []) or []
names = [a["name"] for a in assets]
by_name = {a["name"]: a["browser_download_url"] for a in assets}
isa = "arm64" if arch in ("aarch64", "arm64") else "amd64"

def pick(patterns):
    for pat in patterns:
        for n in names:
            if re.search(pat, n):
                return n
    return None

def pick_max(patterns, key):
    cand = [n for pat in patterns for n in names if re.search(pat, n)]
    if not cand:
        return None
    return max(cand, key=key)

chosen = None
if fam == "apt":
    if code.startswith("ubuntu"):
        alt = r"ubuntu[-_.]?%s" % re.escape(code[len("ubuntu"):])   # 22.04 / 24.04 / 26.10
    else:
        alt = r"debian[-_.]?%s" % re.escape(code)                   # trixie / bookworm
    chosen = pick([r"%s.*%s\.deb$" % (alt, isa)])
elif fam == "dnf":
    chosen = (pick([r"\.fc%s\.%s\.rpm$" % (re.escape(fed), "x86_64" if isa == "amd64" else isa)])
              or pick_max([r"\.fc\d+\.%s\.rpm$" % ("x86_64" if isa == "amd64" else isa)],
                          lambda n: int(re.search(r"\.fc(\d+)\.", n).group(1))))
elif fam == "zypper":
    chosen = (pick([r"suse\.%s\..*%s\.rpm$" % (re.escape(suse), "x86_64" if isa == "amd64" else isa)])
              or pick_max([r"suse\..*%s\.rpm$" % ("x86_64" if isa == "amd64" else isa)], lambda n: len(n)))
elif fam == "pacman":
    chosen = pick([r"\.pkg\.tar\.zst$"])

kind = None
if chosen and chosen.endswith(".deb"):        kind = "deb"
elif chosen and chosen.endswith(".rpm"):      kind = "rpm"
elif chosen and chosen.endswith(".pkg.tar.zst"): kind = "pkg"

if not chosen:
    chosen = pick([r"%s\.AppImage$" % ("aarch64" if isa == "arm64" else "x86_64")])
    kind = "appimage" if chosen else None

if not chosen:
    sys.exit(1)

print("%s|%s|%s" % (kind, d.get("tag_name", "?"), by_name[chosen]))
PY
)" || true

  SUNSHINE_KIND="${out%%|*}"; out="${out#*|}"
  SUNSHINE_TAG="${out%%|*}";  SUNSHINE_URL="${out#*|}"
  [ -n "${SUNSHINE_KIND:-}" ] && [ -n "${SUNSHINE_URL:-}" ]
}

# =============================================================================
#  Plan (--check) — nic nie zmienia, tylko pokazuje co by zrobił
# =============================================================================
if [ "$CHECK" -eq 1 ]; then
  echo
  echo "=== PLAN (--check, nic nie zmieniam) ==="
  printf '  %-18s %s\n' "dystrybucja" "${PRETTY_NAME:-$DISTRO_ID}"
  printf '  %-18s %s\n' "rodzina pakietów" "$FAMILY${CODENAME:+ ($CODENAME)}${SUSE_FLAVOR:+ ($SUSE_FLAVOR)}"
  printf '  %-18s %s\n' "architektura" "$ARCH"
  printf '  %-18s %s\n' "profil" "$PROFILE"
  printf '  %-18s %s\n' "kontener" "$CONTAINER"
  printf '  %-18s %s\n' "systemd" "$([ "$HAS_SYSTEMD" -eq 1 ] && echo tak || echo NIE)"
  printf '  %-18s %s\n' "GPU" "${GPU_NAME:-brak} ${DRV_VER:+driver $DRV_VER}"
  printf '  %-18s %s\n' "enkoder" "${ENCODER:-brak}"
  printf '  %-18s %s\n' "wyświetlanie" "$DISPLAY_MODE"
  printf '  %-18s %s\n' "HDR" "$([ "$WANT_HDR" -eq 1 ] && echo "żądany (na Linux/X11: warunkowy, patrz docs/ROADMAP-NONVM.md)" || echo nie)"
  echo
  echo "  Sunshine:"
  if sunshine_resolve; then
    printf '    %-14s %s\n' "tag" "$SUNSHINE_TAG"
    printf '    %-14s %s\n' "typ pakietu" "$SUNSHINE_KIND"
    printf '    %-14s %s\n' "URL" "$SUNSHINE_URL"
  else
    echo "    nie udało się rozwiązać assetu (sieć? limit API? użyj GH_TOKEN_FILE)"
  fi
  echo
  echo "  Braki w tym środowisku:"
  [ "$DEV_UINPUT" -eq 0 ] && echo "    - /dev/uinput: brak wirtualnego pada/klawiatury (dodaj --device /dev/uinput)"
  [ "$DEV_TUN" -eq 0 ]    && echo "    - /dev/net/tun: brak Tailscale (dodaj --device /dev/net/tun --cap-add NET_ADMIN)"
  [ "$DEV_DRI" -eq 0 ]    && echo "    - /dev/dri: brak dostępu do GPU (dodaj --gpus all lub --device /dev/dri)"
  [ "$HAS_SYSTEMD" -eq 0 ] && echo "    - brak systemd: usługi będą startować skryptami, nie przez systemctl"
  [ "$DEV_UINPUT" -eq 1 ] && [ "$DEV_TUN" -eq 1 ] && [ "$HAS_SYSTEMD" -eq 1 ] && echo "    (brak — środowisko kompletne)"
  exit 0
fi

[ "$(id -u)" -eq 0 ] || die "uruchom jako root (sudo) — albo najpierw 'bash $0 --check'"
[ "$GPU_VENDOR" = none ] && die "nie znaleziono GPU (VGA/3D) — to nie jest maszyna z GPU"

mkdir -p "$STATE_DIR" "$CACHE_DIR"

# =============================================================================
#  Warstwa pakietów: role zamiast sztywnych list per dystrybucja
# =============================================================================
pkg_has() {
  case "$FAMILY" in
    apt)    apt-cache show "$1" >/dev/null 2>&1 ;;
    dnf)    rpm -q "$1" >/dev/null 2>&1 || dnf -q list --available "$1" >/dev/null 2>&1 ;;
    pacman) pacman -Si "$1" >/dev/null 2>&1 ;;
    zypper) zypper -q info "$1" >/dev/null 2>&1 ;;
  esac
}

pkg_update() {
  case "$FAMILY" in
    apt)
      # 30 min świeżości = nie ma po co odpytywać archiwów ponownie
      if [ -n "$(find /var/lib/apt/lists -maxdepth 1 -name '*Packages*' -newermt '-30 minutes' -print -quit 2>/dev/null)" ]; then
        info "apt: listy świeże (<30 min) — pomijam update"
      else
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
      fi ;;
    dnf)    dnf -q makecache >/dev/null 2>&1 || true ;;
    pacman) : ;;  # sync robimy tylko gdy czegoś brakuje (patrz pkg_install)
    zypper) zypper -q --gpg-auto-import-keys refresh >/dev/null 2>&1 || true ;;
  esac
}

pkg_install() {
  [ $# -gt 0 ] || return 0
  case "$FAMILY" in
    apt)    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$@" ;;
    dnf)    dnf install -y -q "$@" ;;
    pacman) pacman -S --noconfirm --needed "$@" ;;
    zypper) zypper -q install -y --no-recommends "$@" ;;
  esac
}

# pkg_role <rola> <kandydat...> -> wypisuje pierwszą dostępną nazwę pakietu
pkg_role() {
  local role="$1"; shift
  local c
  for c in "$@"; do
    if pkg_has "$c"; then printf '%s\n' "$c"; return 0; fi
  done
  warn "brak pakietu dla roli '$role' (próbowano: $*)"
  return 1
}

# =============================================================================
#  2/11 Prefetch równoległy + pakiety (to największy zysk czasu)
# =============================================================================
log "2/11 Prefetch równoległy + pakiety systemowe"

PREFETCH_DIR=/tmp/streamhost-prefetch
rm -rf "$PREFETCH_DIR"; mkdir -p "$PREFETCH_DIR"

# --- Sunshine: rozwiąż asset i pobierz w tle, równolegle z apt/dnf ---
prefetch_sunshine() {
  sunshine_resolve || { echo fail > "$PREFETCH_DIR/sunshine.status"; return 0; }
  echo "$SUNSHINE_KIND|$SUNSHINE_TAG|$SUNSHINE_URL" > "$PREFETCH_DIR/sunshine.meta"
  local ext="$SUNSHINE_KIND"
  [ "$SUNSHINE_KIND" = appimage ] && ext=AppImage
  curl -fsSL --retry 2 --max-time 600 -o "$PREFETCH_DIR/sunshine.$ext" "$SUNSHINE_URL" \
    && echo ok > "$PREFETCH_DIR/sunshine.status" \
    || echo fail > "$PREFETCH_DIR/sunshine.status"
}

# --- Tailscale: pobierz instalator, nie uruchamiaj jeszcze ---
prefetch_tailscale() {
  if have tailscale; then echo ok > "$PREFETCH_DIR/tailscale.status"; return 0; fi
  curl -fsSL --retry 2 --max-time 180 -o "$PREFETCH_DIR/tailscale-install.sh" https://tailscale.com/install.sh \
    && echo ok > "$PREFETCH_DIR/tailscale.status" \
    || echo fail > "$PREFETCH_DIR/tailscale.status"
}

# --- OpenCode: instalator pobierz w tle ---
prefetch_opencode() {
  [ "$WITH_OPENCODE" -eq 1 ] || { echo skip > "$PREFETCH_DIR/opencode.status"; return 0; }
  [ -x /root/.opencode/bin/opencode ] && { echo ok > "$PREFETCH_DIR/opencode.status"; return 0; }
  curl -fsSL --retry 2 --max-time 300 -o "$PREFETCH_DIR/opencode-install.sh" https://opencode.ai/install \
    && echo ok > "$PREFETCH_DIR/opencode.status" \
    || echo fail > "$PREFETCH_DIR/opencode.status"
}

prefetch_sunshine &  PSUN=$!
prefetch_tailscale & PTS=$!
prefetch_opencode &  POC=$!

pkg_update

# role -> konkretne nazwy pakietów w tej dystrybucji
PKGS=()
add_role() { local p; p="$(pkg_role "$@" 2>/dev/null)" && PKGS+=("$p"); }

add_role xorg     xorg                  xorg-x11-server-Xorg  xorg-server
add_role xinit    xinit                 xorg-x11-xinit        xorg-xinit
add_role xdpyinfo x11-utils             xorg-x11-utils        xorg-xdpyinfo
add_role xrandr   x11-xserver-utils     xorg-x11-server-utils xorg-xrandr xrandr
add_role xsetroot x11-xserver-utils     xorg-x11-server-utils xorg-xsetroot xsetroot
add_role glxinfo  mesa-utils            mesa-demos            Mesa-demo-x
add_role openbox  openbox
add_role xterm    xterm
add_role dbus     dbus-x11              dbus-tools            dbus
add_role ffmpeg   ffmpeg
add_role curl     curl
add_role unzip    unzip
add_role python3  python3
add_role pciutils pciutils

[ ${#PKGS[@]} -gt 0 ] || die "nie udało się rozwiązać żadnego pakietu bazowego"
# deduplikacja: pacman/zypper odrzucają powtórzone cele
mapfile -t PKGS < <(printf '%s\n' "${PKGS[@]}" | awk 'NF && !seen[$0]++')
info "pakiety bazowe (${#PKGS[@]}): ${PKGS[*]}"
pkg_install "${PKGS[@]}" || warn "część pakietów bazowych nie zainstalowała się — sprawdź log"

# ffmpeg bywa poza repo (Fedora: RPM Fusion, openSUSE: Packman) — to nie blokuje setupu
have ffmpeg || warn "brak ffmpeg w repo — self-test NVENC będzie pominięty (Fedora: RPM Fusion, openSUSE: Packman)"

# /dev/uinput: wirtualny pad/klawiatura Sunshine
if [ "$DEV_UINPUT" -eq 0 ]; then
  log "brak /dev/uinput — próbuję moduł uinput"
  modprobe uinput 2>/dev/null || warn "modprobe uinput nie powiodło się (kontener? brak modułu w kernelu?)"
  if [ -e /dev/uinput ]; then
    DEV_UINPUT=1
    [ "$HAS_SYSTEMD" -eq 1 ] && echo uinput > /etc/modules-load.d/uinput.conf
  fi
fi
# /dev/net/tun: bez niego Tailscale nie stworzy interfejsu
if [ "$DEV_TUN" -eq 0 ] && [ "$HAS_SYSTEMD" -eq 1 ]; then
  mkdir -p /dev/net
  [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 2>/dev/null || true
  chmod 666 /dev/net/tun 2>/dev/null || true
  [ -e /dev/net/tun ] && DEV_TUN=1
fi

wait "$PSUN" "$PTS" "$POC" 2>/dev/null || true
info "prefetch: sunshine=$(cat "$PREFETCH_DIR/sunshine.status" 2>/dev/null || echo brak) \
tailscale=$(cat "$PREFETCH_DIR/tailscale.status" 2>/dev/null || echo brak) \
opencode=$(cat "$PREFETCH_DIR/opencode.status" 2>/dev/null || echo brak)"

# =============================================================================
#  3/11 Sterownik GPU
# =============================================================================
log "3/11 Sterownik GPU"
if [ "$GPU_VENDOR" = nvidia ] && [ "$SKIP_DRIVER" -eq 0 ] && [ -z "$DRV_VER" ]; then
  warn "brak działającego sterownika NVIDIA — instaluję"
  case "$FAMILY" in
    apt)
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ubuntu-drivers-common 2>/dev/null || true
      if have ubuntu-drivers; then
        ubuntu-drivers install || warn "ubuntu-drivers install nie powiódł się"
      else
        # Debian: nie ma ubuntu-drivers — bierzemy to, co jest w repo
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nvidia-driver firmware-misc-nonfree 2>/dev/null \
          || warn "nie udało się zainstalować nvidia-driver"
      fi ;;
    dnf)    dnf install -y -q akmod-nvidia xorg-x11-drv-nvidia-cuda || warn "instalacja RPM Fusion/nvidia nie powiodła się" ;;
    pacman) pacman -S --noconfirm --needed nvidia nvidia-utils || warn "instalacja nvidia nie powiodła się" ;;
    zypper) zypper -q install -y nvidia-video-G06 nvidia-gl-G06 || warn "instalacja nvidia nie powiodła się" ;;
  esac

  if [ "$HAS_SYSTEMD" -eq 1 ]; then
    # oneshot: po restarcie dokończy bootstrap automatycznie
    cat > /etc/systemd/system/streamhost-resume.service <<EOF
[Unit]
Description=Wznowienie bootstrapu streamhosta po instalacji sterownika
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $0 --skip-driver$([ "$WITH_XONOTIC" -eq 1 ] && echo ' --with-xonotic')
ExecStartPost=/bin/systemctl disable streamhost-resume.service

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable streamhost-resume.service
    warn "ZRÓB REBOOT: 'systemctl reboot'. Po starcie setup dokończy się sam."
    exit 0
  fi
  warn "brak systemd — po instalacji sterownika zrestartuj maszynę i uruchom skrypt ponownie"
else
  info "pomijam instalację sterownika ($([ "$SKIP_DRIVER" -eq 1 ] && echo --skip-driver) ${DRV_VER:+driver $DRV_VER})"
fi

# =============================================================================
#  4/11 Xorg headless
# =============================================================================
log "4/11 Xorg headless"
RES_W="${RESOLUTION%x*}"; RES_H="${RESOLUTION#*x}"
if [ -z "$RESOLUTION" ]; then RES_W=1920; RES_H=1080
else
  case "$RES_W$RES_H" in *[!0-9]*|"") die "--resolution musi być w formacie WxH, np. 2560x1440 (dostałem: $RESOLUTION)" ;; esac
fi
FPS_CFG="${TARGET_FPS:-60}"

XORG_CONF=/etc/X11/xorg.conf
mkdir -p /etc/X11
if [ "$GPU_VENDOR" = nvidia ]; then
  RAW_BUS="$(nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader 2>/dev/null | head -1)"
  IFS=':.' read -r _dom _bus _dev _func <<< "$RAW_BUS"
  BUSID="PCI:$((16#${_bus:-0})):$((16#${_dev:-0})):$((16#${_func:-0}))"
  info "BusID NVIDIA: $BUSID"
  if [ "$FPS_CFG" -gt 60 ] 2>/dev/null; then
    XORG_MODES="\"${RES_W}x${RES_H}_${FPS_CFG}\" \"${RES_W}x${RES_H}\""
  else
    XORG_MODES="\"${RES_W}x${RES_H}\""
  fi
  # Tryby 120 Hz muszą być zadeklarowane jawnie — bez EDID Xorg ich nie wymyśli.
  cat > "$XORG_CONF" <<EOF
# Wygenerowane przez bootstrap.sh — headless X na NVIDIA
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
    HorizSync       30.0 - 200.0
    VertRefresh     50.0 - 165.0
    Option         "DPMS" "false"
    # Modeline z 'cvt -r' (reduced blanking) — 120 Hz i 144 Hz
    Modeline "1920x1080_120"  285.25  1920 1968 2000 2080  1080 1083 1088 1144 +hsync -vsync
    Modeline "1920x1080_144"  452.50  1920 2088 2296 2672  1080 1083 1088 1177 -hsync +vsync
    Modeline "2560x1440_120"  497.25  2560 2608 2640 2720  1440 1443 1448 1525 +hsync -vsync
    Modeline "2560x1440_144"  808.75  2560 2792 3072 3584  1440 1443 1448 1568 -hsync +vsync
    Modeline "3840x2160_60"   533.00  3840 3888 3920 4000  2160 2163 2168 2222 +hsync -vsync
    Modeline "3840x2160_120" 1097.25  3840 3888 3920 4000  2160 2163 2168 2287 +hsync -vsync
EndSection

Section "Screen"
    Identifier     "Screen0"
    Device         "Device0"
    Monitor        "Monitor0"
    DefaultDepth    24
    SubSection     "Display"
        Depth       24
        Modes       ${XORG_MODES}
        Virtual     3840 2160
    EndSubSection
EndSection
EOF
else
  warn "AMD/Intel: Xorg 'modesetting' (best-effort — headless może wymagać dummy plug/EDID)"
  cat > "$XORG_CONF" <<EOF
# Wygenerowane przez bootstrap.sh — headless X (modesetting)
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
    HorizSync       30.0 - 200.0
    VertRefresh     50.0 - 165.0
EndSection

Section "Screen"
    Identifier     "Screen0"
    Device         "Device0"
    Monitor        "Monitor0"
    DefaultDepth    24
    SubSection     "Display"
        Depth       24
        Modes       "${RES_W}x${RES_H}"
        Virtual     3840 2160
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

# start Xorg już teraz — kolejne etapy pytają serwer X o złącze i tryby
if [ "$HAS_SYSTEMD" -eq 1 ]; then
  systemctl daemon-reload
  systemctl enable --now xorg-headless.service openbox.service
  for _ in $(seq 1 20); do [ -e /tmp/.X11-unix/X0 ] && break; sleep 0.5; done
else
  warn "brak systemd — Xorg uruchomię skryptem na końcu (krok 10/11)"
fi
DISPLAY=:0 xdpyinfo >/dev/null 2>&1 || warn "Xorg jeszcze nie odpowiada — sprawdzę ponownie na końcu"

# =============================================================================
#  5/11 Dźwięk (wirtualny sink = źródło przechwytywane przez Sunshine)
# =============================================================================
log "5/11 Dźwięk"
AUDIO_SERVICE=""
if have pactl && pactl info >/dev/null 2>&1; then
  info "wykryto działający serwer audio — dodaję wirtualny sink"
  pactl load-module module-null-sink sink_name=virtual_speaker \
        sink_properties=device.description=VirtualSpeaker format=s16le rate=48000 channels=2 >/dev/null 2>&1 || true
  pactl set-default-sink virtual_speaker >/dev/null 2>&1 || true
  mkdir -p /root/.config/pulse
  cat > /root/.config/pulse/default.pa <<'EOF'
.include /etc/pulse/default.pa
load-module module-null-sink sink_name=virtual_speaker sink_properties=device.description=VirtualSpeaker format=s16le rate=48000 channels=2
set-default-sink virtual_speaker
EOF
else
  AUDIO_SKIP=0
  if [ "$PROFILE" = container ] && [ "$HAS_SYSTEMD" -eq 0 ]; then
    warn "audio: brak serwera audio w kontenerze — pomijam (dodaj --device /dev/snd i uruchom pipewire/pulseaudio)"
    AUDIO_SKIP=1
  elif pkg_has pipewire; then
    # PipeWire jest domyślny na Ubuntu 24.04+/Fedora — nie dokładaj pulseaudio obok niego
    info "wykryto PipeWire — doinstalowuję pipewire-pulse (null-sink doda się w sesji)"
    PW_PKG="$(pkg_role pipewire-pulse pipewire-pulse pipewire-audio 2>/dev/null || true)"
    [ -n "$PW_PKG" ] && pkg_install "$PW_PKG" || true
  else
    AUD_PKG="$(pkg_role pulseaudio pulseaudio pulseaudio-utils 2>/dev/null || true)"
    [ -n "$AUD_PKG" ] && pkg_install "$AUD_PKG" || warn "audio: nie udało się doinstalować pulseaudio"
  fi
  if [ "$AUDIO_SKIP" -eq 0 ]; then
  mkdir -p /etc/pulse
  grep -q 'virtual_speaker' /etc/pulse/system.pa 2>/dev/null || cat >> /etc/pulse/system.pa <<'EOF'

### streaming: wirtualny głośnik (monitor = źródło dla Sunshine)
load-module module-null-sink sink_name=virtual_speaker sink_properties=device.description=VirtualSpeaker format=s16le rate=48000 channels=2
set-default-sink virtual_speaker
EOF
  [ -f /etc/pulse/system.pa ] && sed -i 's|^load-module module-native-protocol-unix.*$|load-module module-native-protocol-unix auth-anonymous=1|' /etc/pulse/system.pa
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
fi

# =============================================================================
#  6/11 Sunshine (wersja dobrana do sterownika, pakiet dobrany do dystrybucji)
# =============================================================================
log "6/11 Sunshine"
SUNSHINE_KIND=""; SUNSHINE_TAG=""; SUNSHINE_URL=""
[ -f "$PREFETCH_DIR/sunshine.meta" ] && IFS='|' read -r SUNSHINE_KIND SUNSHINE_TAG SUNSHINE_URL < "$PREFETCH_DIR/sunshine.meta"

install_sunshine() {
  local kind="$1" file="$2"
  case "$kind" in
    deb)
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --allow-downgrades "$file" ;;
    rpm)
      if [ "$FAMILY" = zypper ]; then
        zypper -q install -y --allow-unsigned-rpm "$file"
      else
        dnf install -y -q "$file"
      fi ;;
    pkg)
      pacman -U --noconfirm "$file" ;;
    appimage)
      mkdir -p /opt/sunshine
      install -m 0755 "$file" /opt/sunshine/Sunshine.AppImage
      cat > /usr/local/bin/sunshine <<'EOS'
#!/usr/bin/env bash
exec /opt/sunshine/Sunshine.AppImage --appimage-extract-and-run "$@"
EOS
      chmod 0755 /usr/local/bin/sunshine ;;
  esac
}

if have sunshine; then
  info "Sunshine już zainstalowany: $(sunshine --version 2>&1 | grep -i version | tail -1 || echo '?')"
elif [ "$(cat "$PREFETCH_DIR/sunshine.status" 2>/dev/null || echo brak)" = ok ]; then
  EXT="$SUNSHINE_KIND"; [ "$SUNSHINE_KIND" = appimage ] && EXT=AppImage
  info "instaluję Sunshine $SUNSHINE_TAG ($SUNSHINE_KIND) z prefetch"
  install_sunshine "$SUNSHINE_KIND" "$PREFETCH_DIR/sunshine.$EXT" || die "instalacja Sunshine nie powiodła się"
else
  warn "prefetch Sunshine nie powiódł się — próbuję jeszcze raz na żywo"
  sunshine_resolve || die "nie udało się rozwiązać assetu Sunshine"
  EXT="$SUNSHINE_KIND"; [ "$SUNSHINE_KIND" = appimage ] && EXT=AppImage
  curl -fsSL --retry 2 --max-time 600 -o "$PREFETCH_DIR/sunshine.$EXT" "$SUNSHINE_URL" \
    || die "pobranie Sunshine nie powiodło się: $SUNSHINE_URL"
  install_sunshine "$SUNSHINE_KIND" "$PREFETCH_DIR/sunshine.$EXT" || die "instalacja Sunshine nie powiodła się"
fi

# --- konfiguracja Sunshine (klucze zgodne z 2026.x: bez 'fps'/'min_fps_factor') ---
mkdir -p /root/.config/sunshine
CAPTURE_CFG=""
case "$DISPLAY_MODE" in
  xorg|xdg) CAPTURE_CFG="x11" ;;
esac
# HDR: Main10/Main10 dla HEVC i AV1 (3 = Main + Main10; 1 znaczy "NIE reklamuj")
HDR_CFG=""
[ "$WANT_HDR" -eq 1 ] && HDR_CFG="hevc_mode = 3
av1_mode = 3
"
cat > /root/.config/sunshine/sunshine.conf <<EOF
# Sunshine — generowane przez bootstrap.sh
address_family = ipv4
port = 47989
origin_web_ui_allowed = wan
channels = 1
${ENCODER:+encoder = $ENCODER}
${CAPTURE_CFG:+capture = $CAPTURE_CFG}
minimum_fps_target = 0
${HDR_CFG}max_bitrate = 150000
EOF

# aplikacje dostępne w Moonlight
CONNECTOR="$(DISPLAY=:0 xrandr 2>/dev/null | awk '/ connected/{print $1; exit}')"
CONNECTOR="${CONNECTOR:-DP-0}"
if [ ! -f /root/.config/sunshine/apps.json ]; then
cat > /root/.config/sunshine/apps.json <<EOF
{
  "env": { "PATH": "\$(PATH):\$(HOME)/.local/bin" },
  "apps": [
    { "name": "Desktop", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }] },
    { "name": "Terminal", "cmd": "xterm -geometry 120x35 -fa Monospace -fs 12", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }] },
    { "name": "Test Pattern (1080p60)", "cmd": "ffplay -f lavfi -i testsrc2=size=1920x1080:rate=60 -fs", "image-path": "desktop.png" },
    { "name": "Xonotic", "cmd": "cd /root/Xonotic && ./xonotic-linux64-sdl +r_fullscreen 1 +vid_vsync 0", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }] },
    { "name": "Steam Big Picture", "detached": ["setsid steam steam://open/bigpicture"], "image-path": "steam.png" }
  ]
}
EOF
fi

# dynamiczna rozdzielczość: skrypt wołany przez Sunshine z SUNSHINE_CLIENT_*
SRC_SM="$(dirname "$0")/scripts/stream-mode.sh"
if [ -f "$SRC_SM" ]; then
  install -m 0755 "$SRC_SM" /usr/local/bin/stream-mode.sh
else
  curl -fsSL --max-time 60 -o /usr/local/bin/stream-mode.sh \
    https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/scripts/stream-mode.sh \
    && chmod 0755 /usr/local/bin/stream-mode.sh \
    || warn "brak stream-mode.sh (lokalnie i z repo) — dynamiczna rozdzielczość wyłączona"
fi

add_gm_apps() {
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
add_gm_apps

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

# =============================================================================
#  7/11 Uprawnienia /dev/uinput
# =============================================================================
log "7/11 Uprawnienia /dev/uinput"
if [ -f /usr/lib/udev/rules.d/60-sunshine.rules ] || [ -f /etc/udev/rules.d/60-sunshine.rules ]; then
  have udevadm && { udevadm control --reload-rules 2>/dev/null || true; udevadm trigger --subsystem-match=misc 2>/dev/null || true; }
else
  cat > /etc/udev/rules.d/60-uinput-streaming.rules <<'EOF'
KERNEL=="uinput", SUBSYSTEM=="misc", OPTIONS+="static_node=uinput", GROUP="input", MODE="0660", TAG+="uaccess"
KERNEL=="uhid", GROUP="input", MODE="0660", TAG+="uaccess"
EOF
  have udevadm && { udevadm control --reload-rules 2>/dev/null || true; udevadm trigger 2>/dev/null || true; }
fi
if [ "$DEV_UINPUT" -eq 1 ]; then
  ls -l /dev/uinput 2>/dev/null || true
else
  warn "brak /dev/uinput — wirtualny pad i klawiatura nie powstaną (kontener: dodaj --device /dev/uinput)"
fi

# =============================================================================
#  8/11 Narzędzia: OpenCode + opcjonalnie GravityMark
# =============================================================================
log "8/11 Narzędzia (OpenCode, benchmarki)"
if [ "$WITH_OPENCODE" -eq 1 ]; then
  OC_BIN=/root/.opencode/bin/opencode
  if [ ! -x "$OC_BIN" ] && [ -f "$PREFETCH_DIR/opencode-install.sh" ]; then
    HOME=/root bash "$PREFETCH_DIR/opencode-install.sh" --no-modify-path >/dev/null 2>&1 || warn "instalacja OpenCode nie powiodła się"
    chown -R root:root /root/.opencode 2>/dev/null || true
  fi
  if [ -x "$OC_BIN" ]; then
    ln -sf "$OC_BIN" /usr/local/bin/opencode
    cat > /etc/profile.d/opencode.sh <<'EOP'
export PATH="$PATH:/root/.opencode/bin"
EOP
    info "OpenCode: $(opencode --version 2>/dev/null || echo 'brak w PATH')"
    info "Logowanie: 'opencode auth login' (albo zmienne ANTHROPIC_API_KEY / OPENAI_API_KEY)"
  else
    warn "OpenCode nie zainstalowany (prefetch: $(cat "$PREFETCH_DIR/opencode.status" 2>/dev/null || echo brak))"
  fi
else
  info "pomijam OpenCode (--no-opencode)"
fi

if [ "$WITH_BENCH" -eq 1 ] && [ ! -x /opt/gravitymark/bin/GravityMark.x64 ]; then
  info "pobieram GravityMark (~190 MB, Vulkan RT)"
  if curl -fsSL --max-time 900 -o /tmp/gravitymark.run https://tellusim.com/download/GravityMark_1.89.run; then
    mkdir -p /opt/gravitymark
    printf 'y\ny\n' | sh /tmp/gravitymark.run --target /opt/gravitymark --nox11 --noexec \
      > /tmp/gravitymark-install.log 2>&1 || warn "instalacja GravityMark nie powiodła się"
    rm -f /tmp/gravitymark.run
    chmod +x /opt/gravitymark/run_*.sh /opt/gravitymark/bin/* 2>/dev/null || true
    add_gm_apps
  else
    warn "nie udało się pobrać GravityMark — pomijam"
  fi
fi

# =============================================================================
#  9/11 Tailscale
# =============================================================================
log "9/11 Tailscale"
if ! have tailscale; then
  if [ -f "$PREFETCH_DIR/tailscale-install.sh" ]; then
    sh "$PREFETCH_DIR/tailscale-install.sh" || warn "instalacja Tailscale nie powiodła się"
  else
    warn "brak instalatora Tailscale (prefetch: $(cat "$PREFETCH_DIR/tailscale.status" 2>/dev/null || echo brak))"
  fi
fi
if have tailscale; then
  if [ "$HAS_SYSTEMD" -eq 1 ]; then
    systemctl enable --now tailscaled
  else
    warn "brak systemd — uruchom 'tailscaled' ręcznie (wymaga /dev/net/tun + NET_ADMIN)"
  fi
  if ! tailscale status >/dev/null 2>&1; then
    if [ -n "${TS_AUTHKEY:-}" ]; then
      tailscale up --authkey "$TS_AUTHKEY" --accept-dns=false --hostname "${TS_HOSTNAME:-gpu-stream}" --timeout 60s \
        || warn "tailscale up nie powiódł się (brak /dev/net/tun?)"
    else
      warn "Tailscale nie jest zalogowany. Uruchom:"
      warn "  tailscale up --accept-dns=false --hostname ${TS_HOSTNAME:-gpu-stream}"
    fi
  fi
fi
info "NIE używaj --advertise-exit-node (AUP dostawcy + niepotrzebne)."

# =============================================================================
#  10/11 Start usług
# =============================================================================
log "10/11 Start usług"
if [ "$HAS_SYSTEMD" -eq 1 ]; then
  systemctl daemon-reload
  systemctl enable --now xorg-headless.service openbox.service
  [ -n "$AUDIO_SERVICE" ] && systemctl enable --now "$AUDIO_SERVICE"
  systemctl enable --now sunshine.service
  for _ in $(seq 1 30); do ss -tln 2>/dev/null | grep -q ':47989' && break; sleep 0.5; done
  [ "$WANT_HDR" -eq 1 ] && warn "HDR żądany, ale X11 headless go nie obsługuje — strumień będzie SDR (szczegóły: docs/ROADMAP-NONVM.md)"
  systemctl is-active xorg-headless openbox sunshine 2>/dev/null || true
  [ -n "$AUDIO_SERVICE" ] && systemctl is-active "$AUDIO_SERVICE" 2>/dev/null || true
else
  # brak systemd (kontener) — generujemy start/stop zamiast unitów
  cat > /usr/local/bin/streamhost-start.sh <<'EOS'
#!/usr/bin/env bash
# Start bez systemd (kontener / brak PID 1 systemd)
set -u
mkdir -p /tmp/.X11-unix /run/user/0; chmod 700 /run/user/0
pgrep -f 'Xorg :0' >/dev/null || { setsid /usr/lib/xorg/Xorg :0 -config /etc/X11/xorg.conf -logfile /var/log/Xorg.0.log -nolisten tcp >/dev/null 2>&1 & }
for _ in $(seq 1 30); do [ -e /tmp/.X11-unix/X0 ] && break; sleep 0.5; done
pgrep -x openbox >/dev/null || { DISPLAY=:0 setsid openbox >/dev/null 2>&1 & }
pgrep -x sunshine >/dev/null || { DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/0 setsid sunshine >/var/log/sunshine.log 2>&1 & }
echo "streamhost: X=$([ -e /tmp/.X11-unix/X0 ] && echo ok || echo fail) sunshine=$(pgrep -x sunshine >/dev/null && echo ok || echo fail)"
EOS
  cat > /usr/local/bin/streamhost-stop.sh <<'EOS'
#!/usr/bin/env bash
pkill -x sunshine 2>/dev/null || true
pkill -x openbox 2>/dev/null || true
pkill -f 'Xorg :0' 2>/dev/null || true
echo "streamhost: zatrzymane"
EOS
  chmod 0755 /usr/local/bin/streamhost-start.sh /usr/local/bin/streamhost-stop.sh
  /usr/local/bin/streamhost-start.sh || warn "start bez systemd nie powiódł się"
fi

# =============================================================================
#  11/11 Weryfikacja + kredencjały
# =============================================================================
log "11/11 Weryfikacja"
DISPLAY=:0 xdpyinfo 2>/dev/null | grep -E 'dimensions|depth of root' || warn "X nie odpowiada — sprawdź /var/log/Xorg.0.log"
DISPLAY=:0 glxinfo -B 2>/dev/null | grep -E 'OpenGL renderer|OpenGL version' || warn "brak akceleracji GL"
ss -tlnp 2>/dev/null | grep -E '4798|4799' | awk '{print "listen:", $4}' || true
have tailscale && { tailscale ip -4 2>/dev/null || true; }
have opencode && echo "opencode: $(opencode --version 2>/dev/null)"

if [ ! -f /root/.config/sunshine/sunshine_state.json ]; then
  WEBUI_USER="${WEBUI_USER:-admin}"
  WEBUI_PASS="${WEBUI_PASS:-$(head -c9 /dev/urandom | base64 | tr -d '/+=')}"
  DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/0 sunshine --creds "$WEBUI_USER" "$WEBUI_PASS" 2>/dev/null || true
  echo "$WEBUI_PASS" > /root/.sunshine_webui_pass
  chmod 600 /root/.sunshine_webui_pass
  info "Web UI: https://<tailscale-ip>:47990  user=$WEBUI_USER pass=$WEBUI_PASS"
fi

if [ "$GPU_VENDOR" = nvidia ] && have ffmpeg; then
  info "test NVENC (10 s, 1080p60)"
  if ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=60 -t 10 \
       -c:v h264_nvenc -preset p4 -b:v 20M -y /tmp/nvenc-selftest.mp4 >/dev/null 2>&1; then
    info "NVENC: OK ($(du -h /tmp/nvenc-selftest.mp4 2>/dev/null | cut -f1))"
  else
    warn "NVENC nie działa — sprawdź zgodność wersji Sunshine ze sterownikiem (patrz docs/TROUBLESHOOTING.md)"
  fi
fi

if [ "$WITH_XONOTIC" -eq 1 ] && [ ! -d /root/Xonotic ]; then
  info "Xonotic (darmowa gra do testu 1080p60)"
  curl -fsSL --max-time 900 -o /root/xonotic.zip https://dl.xonotic.org/xonotic-0.8.6.zip \
    && unzip -q /root/xonotic.zip -d /root && rm -f /root/xonotic.zip
fi

log "GOTOWE"
cat <<'EOT'

Parowanie klienta:
  1) Moonlight -> Add PC -> <tailscale-ip-host>  (PIN pojawi się w Moonlight)
  2) na hoście:
     curl -sk -u admin:$(cat /root/.sunshine_webui_pass) -X POST https://127.0.0.1:47990/api/pin \
          -H 'Content-Type: application/json' -d '{"pin":"1234","name":"klient"}'
     (albo: ./scripts/pair-client.sh 1234 klient)
  3) w Moonlight: dopasuj rozdzielczość/FPS do klienta — resztą zajmie się stream-mode.sh

Uwaga: to maszyna płatna za godzinę — po testach ZTERMINUJ instancję.
EOT
