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
DESKTOP=none          # none|xorg = dzisiejszy Xorg; hyprland|sway|auto = Wayland
THEME_SEED=""
THEME_MODE=dark
WALLPAPER_SRC=""

usage() {
  cat <<'EOF'
bootstrap.sh — host streamingu Moonlight/Sunshine (VM, bare metal, kontener)

Użycie:
  sudo bash bootstrap.sh                     # Xorg headless (ścieżka sprawdzona)
  sudo bash bootstrap.sh --check             # plan, nic nie zmienia
  sudo bash bootstrap.sh --desktop auto      # Hyprland (lub sway), motyw Material You
  sudo bash bootstrap.sh --desktop hyprland  # wymuś Hyprland
  sudo bash bootstrap.sh --desktop sway      # wymuś sway
  sudo bash bootstrap.sh --hdr               # 10-bit, gdy środowisko pozwala
  sudo bash bootstrap.sh --fps 120 --resolution 2560x1440
  sudo bash bootstrap.sh --with-xonotic      # + darmowa gra testowa
  sudo bash bootstrap.sh --with-benchmarks   # + GravityMark (Vulkan RT)
  sudo bash bootstrap.sh --no-opencode       # bez agenta AI
  sudo bash bootstrap.sh --skip-driver       # nie ruszaj sterownika GPU
  sudo TS_AUTHKEY=tskey-auth-xxx bash bootstrap.sh   # Tailscale bez przeglądarki

Motyw: --theme-seed '#2E7D6B' --theme-mode dark|light --wallpaper /ścieżka.jpg

Dystrybucje: Ubuntu, Debian, Fedora, Arch, openSUSE (apt/dnf/pacman/zypper).
EOF
}

while [ $# -gt 0 ]; do
  a="$1"
  case "$a" in
    --with-xonotic)    WITH_XONOTIC=1; shift ;;
    --no-opencode)     WITH_OPENCODE=0; shift ;;
    --with-benchmarks) WITH_BENCH=1; shift ;;
    --skip-driver)     SKIP_DRIVER=1; shift ;;
    --check|--dry-run) CHECK=1; shift ;;
    --hdr)             WANT_HDR=1; shift ;;
    --fps)             TARGET_FPS="${2:-}"; shift 2 ;;
    --fps=*)           TARGET_FPS="${a#*=}"; shift ;;
    --resolution)      RESOLUTION="${2:-}"; shift 2 ;;
    --resolution=*)    RESOLUTION="${a#*=}"; shift ;;
    --profile=*)       PROFILE="${a#*=}"; shift ;;
    --desktop)         DESKTOP="${2:-none}"; shift 2 ;;
    --desktop=*)       DESKTOP="${a#*=}"; shift ;;
    --theme-seed)      THEME_SEED="${2:-}"; shift 2 ;;
    --theme-seed=*)    THEME_SEED="${a#*=}"; shift ;;
    --theme-mode)      THEME_MODE="${2:-dark}"; shift 2 ;;
    --theme-mode=*)    THEME_MODE="${a#*=}"; shift ;;
    --wallpaper)       WALLPAPER_SRC="${2:-}"; shift 2 ;;
    --wallpaper=*)     WALLPAPER_SRC="${a#*=}"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "Nieznany argument: $a (użyj --help)"; exit 1 ;;
  esac
done

case "$DESKTOP" in
  none|xorg|"") DESKTOP=none ;;
  auto|hyprland|sway) ;;
  *) echo "--desktop: dozwolone none, xorg, auto, hyprland, sway (dostałem: $DESKTOP)"; exit 1 ;;
esac
case "$THEME_MODE" in dark|light) ;; *) echo "--theme-mode: dark albo light"; exit 1 ;; esac

if [ -n "$RESOLUTION" ]; then
  case "$RESOLUTION" in
    *x*) RES_W_CHK="${RESOLUTION%x*}"; RES_H_CHK="${RESOLUTION#*x}" ;;
    *)   RES_W_CHK=""; RES_H_CHK="" ;;
  esac
  case "$RES_W_CHK" in ''|*[!0-9]*) echo "--resolution: format WxH, np. 2560x1440 (dostałem: $RESOLUTION)"; exit 1 ;; esac
  case "$RES_H_CHK" in ''|*[!0-9]*) echo "--resolution: format WxH, np. 2560x1440 (dostałem: $RESOLUTION)"; exit 1 ;; esac
fi
if [ -n "$TARGET_FPS" ]; then
  case "$TARGET_FPS" in
    *[!0-9]*) echo "--fps: liczba całkowita 24-480 (dostałem: $TARGET_FPS)"; exit 1 ;;
  esac
  { [ "$TARGET_FPS" -ge 24 ] && [ "$TARGET_FPS" -le 480 ]; } \
    || { echo "--fps: dozwolone 24-480 (dostałem: $TARGET_FPS)"; exit 1; }
fi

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

# --- wybór kompozytora Wayland (Hyprland, gdy jest; inaczej sway) -----------
SH_USER=streamhost
SH_HOME=/home/streamhost
COMPOSITOR=""

resolve_compositor() {
  local want="${1:-auto}"
  COMPOSITOR=""
  case "$want" in
    hyprland)
      pkg_has hyprland || return 1
      COMPOSITOR=hyprland ;;
    sway)
      pkg_has sway || return 1
      COMPOSITOR=sway ;;
    auto)
      if pkg_has hyprland; then COMPOSITOR=hyprland
      elif pkg_has sway;   then COMPOSITOR=sway
      else return 1
      fi ;;
    *) return 1 ;;
  esac
}

# Port wyjścia: X11 (domyślnie, ścieżka sprawdzona) albo Wayland (--desktop)
DISPLAY_MODE=xorg
[ "$DESKTOP" != none ] && DISPLAY_MODE=wayland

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
  printf '  %-18s %s\n' "tryb startowy" "${RESOLUTION:-1920x1080}@${TARGET_FPS:-60}"
  printf '  %-18s %s\n' "wyświetlanie" "$DISPLAY_MODE"
  if [ "$DISPLAY_MODE" = wayland ]; then
    if resolve_compositor "$DESKTOP"; then
      printf '  %-18s %s\n' "kompozytor" "$COMPOSITOR"
      printf '  %-18s %s\n' "użytkownik" "$SH_USER ($SH_HOME)"
      printf '  %-18s %s\n' "motyw" "Material You, tryb $THEME_MODE${THEME_SEED:+ (seed $THEME_SEED)}"
      [ "$DESKTOP" = auto ] && printf '  %-18s %s\n' "" "(auto: Hyprland gdy dostępny, inaczej sway)"
      [ "$COMPOSITOR" = sway ] && [ "$DESKTOP" = auto ] && \
        printf '  %-18s %s\n' "" "(brak Hyprland w repo — sway; na Ubuntu LTS to oczekiwane)"
    else
      printf '  %-18s %s\n' "kompozytor" "BRAK pakietu dla '$DESKTOP' (Hyprland/sway)"
    fi
  fi
  printf '  %-18s %s\n' "HDR" "$([ "$WANT_HDR" -eq 1 ] && echo "żądany (warunkowy — 10-bit gdy środowisko pozwala, inaczej SDR)" || echo nie)"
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

if [ "$DISPLAY_MODE" = xorg ]; then
  add_role xorg     xorg                  xorg-x11-server-Xorg  xorg-server
  add_role xinit    xinit                 xorg-x11-xinit        xorg-xinit
  add_role xdpyinfo x11-utils             xorg-x11-utils        xorg-xdpyinfo
  add_role xrandr   x11-xserver-utils     xorg-x11-server-utils xorg-xrandr xrandr
  add_role xsetroot x11-xserver-utils     xorg-x11-server-utils xorg-xsetroot xsetroot
  add_role glxinfo  mesa-utils            mesa-demos            Mesa-demo-x
  add_role openbox  openbox
  add_role xterm    xterm
  # Xvfb: kontenerowy serwer X bez VT/logind (ścieżka inputu przez XTest).
  add_role xvfb     xvfb                  xorg-x11-server-Xvfb  xorg-server-xvfb
  # Pluginy platform Qt6 (xcb/minimal/offscreen): bez libqxcb.so Sunshine
  # w trybie X11 pada na starcie traya ("Could not find plugin xcb").
  add_role qpa      qt6-qpa-plugins       qt6-qtbase-gui        qt6-base
  # python3-dbus: minimalny StatusNotifierWatcher (tray Sunshine, tryb X11).
  add_role pydbus   python3-dbus          python3-dbus          python-dbus
fi
# pactl jest wymagany przez streamhost-audio.sh (sinki Sunshine) i sesję
add_role pactl    pulseaudio-utils    pulseaudio-utils    libpulse
add_role dbus     dbus-x11              dbus-tools            dbus        dbus-1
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
#  Środowisko graficzne Wayland (Hyprland / sway) + Material You
# =============================================================================
REPO_RAW="https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main"
HELPER_DIR=/usr/local/lib/streamhost
SH_RUN=/run/streamhost

run_as_sh() {
  if have runuser; then
    runuser -u "$SH_USER" -- env HOME="$SH_HOME" XDG_RUNTIME_DIR="$SH_RUN" "$@"
  else
    su -s /bin/bash "$SH_USER" -c "$(printf '%q ' "$@")"
  fi
}

fetch_helper() {
  local name="$1" dest="$HELPER_DIR/$1" src
  src="$(dirname "$0")/scripts/$name"
  mkdir -p "$HELPER_DIR"
  if [ -f "$src" ]; then
    install -m 0755 "$src" "$dest"
  else
    curl -fsSL --max-time 90 -o "$dest" "$REPO_RAW/scripts/$name" && chmod 0755 "$dest" \
      || die "nie udało się pobrać scripts/$name (sieć?)"
  fi
}

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

setup_wayland_desktop() {
  log "4/11 Środowisko graficzne (Wayland: $COMPOSITOR + Material You)"

  if ! resolve_compositor "$DESKTOP"; then
    die "brak pakietu kompozytora '$DESKTOP' — dostępne są tylko te z repo dystrybucji"
  fi
  info "kompozytor: $COMPOSITOR"

  # --- użytkownik sesji -----------------------------------------------------
  # sway odmawia startu jako root (twardy check w kodzie), więc cała sesja
  # graficzna działa jako dedykowany użytkownik. Sunshine też, żeby miał dostęp
  # do sesyjnego PipeWire, /dev/uinput i socketu Wayland bez uprawnień roota.
  if ! id "$SH_USER" >/dev/null 2>&1; then
    useradd -r -m -d "$SH_HOME" -s /bin/bash "$SH_USER" \
      || die "nie udało się utworzyć użytkownika $SH_USER"
    info "utworzono użytkownika $SH_USER ($SH_HOME)"
  fi
  install -d -o "$SH_USER" -g "$SH_USER" -m 0750 "$SH_HOME"
  local g
  for g in video render input; do
    getent group "$g" >/dev/null 2>&1 || groupadd -f "$g" 2>/dev/null || true
    usermod -aG "$g" "$SH_USER" 2>/dev/null || true
  done
  install -d -o "$SH_USER" -g "$SH_USER" -m 0700 "$SH_RUN"
  printf 'd %s 0700 %s %s -\n' "$SH_RUN" "$SH_USER" "$SH_USER" > /etc/tmpfiles.d/streamhost.conf

  # --- pakiety (role, pierwsza dostępna nazwa wygrywa) ----------------------
  local DPKGS=()
  dadd() {
    local c
    for c in "$@"; do
      if pkg_has "$c"; then DPKGS+=("$c"); break; fi
    done
    return 0   # opcjonalne — brak pakietu nie może przerywać skryptu
  }
  dreq() {
    local role="$1"; shift
    dadd "$@" || die "brak pakietu dla roli '$role' (próbowano: $*)"
  }

  dreq kompozytor "$COMPOSITOR"
  dreq pasek      waybar
  dreq tapeta     swaybg
  dreq zrzut      grim
  dadd terminal   foot kitty
  dadd launcher   wofi fuzzel
  dadd powiadomienia mako-notifier mako dunst
  dadd schowek    wl-clipboard
  dadd xwayland   xwayland xorg-x11-server-Xwayland xorg-xwayland
  dadd portal     xdg-desktop-portal-wlr xdg-desktop-portal-hyprland xdg-desktop-portal-gtk
  dreq qt-wayland qt6-wayland    # Sunshine (Qt) pada bez tego pluginu platformy Wayland
  dadd polkit     hyprpolkitagent lxpolkit polkit-gnome
  dadd seatd      seatd    # dostawca seat dla backendu libinput (input z Moonlighta)
  dadd pactl      pulseaudio-utils libpulse  # pactl dla streamhost-audio.sh (sinki Sunshine)
  dadd inter      fonts-inter rsms-inter-fonts inter-font
  dadd emoji      fonts-noto-color-emoji
  dadd hypr-tools hypridle hyprlock

  mapfile -t DPKGS < <(printf '%s\n' "${DPKGS[@]}" | awk 'NF && !seen[$0]++')
  info "pakiety pulpitu (${#DPKGS[@]}): ${DPKGS[*]}"
  pkg_install "${DPKGS[@]}" || warn "część pakietów pulpitu nie zainstalowała się — sprawdź log"

  # DESKTOP_TERM/DESKTOP_LAUNCH muszą być globalne — używa ich konfiguracja Sunshine
  if   have foot;  then DESKTOP_TERM=foot
  elif have kitty; then DESKTOP_TERM=kitty
  else                  DESKTOP_TERM=xterm
  fi
  if   have wofi;   then DESKTOP_LAUNCH="wofi --show drun"
  elif have fuzzel; then DESKTOP_LAUNCH=fuzzel
  else                   DESKTOP_LAUNCH=true
  fi

  # --- skrypty runtime ------------------------------------------------------
  fetch_helper streamhost-session
  fetch_helper theme-material.py
  fetch_helper ai-issue.sh
  install -m 0755 "$HELPER_DIR/streamhost-session" /usr/local/bin/streamhost-session
  install -m 0755 "$HELPER_DIR/ai-issue.sh" /usr/local/bin/ai-issue.sh

  # --- konfiguracje ---------------------------------------------------------
  local CFG="$SH_HOME/.config"
  local THEME="$CFG/streamhost-theme"
  mkdir -p "$CFG"/{hypr,sway,waybar,wofi,foot,gtk-3.0,gtk-4.0} "$THEME"

  local MODE
  MODE="$(printf '%sx%s@%s' "$RES_W" "$RES_H" "$FPS_CFG")"
  local HDR_SUFFIX="" HDR_RENDER=""
  if [ "$WANT_HDR" -eq 1 ]; then
    HDR_SUFFIX=",bitdepth,10"
    HDR_RENDER='render {
    cm_enabled = true
}'
  fi

  # Waybar ma inne moduły dla Hyprlanda i sway (starsze waybar nie zna wlr/workspaces)
  local WS_MODULE WS_KEY_FORMAT WIN_MODULE
  if [ "$COMPOSITOR" = hyprland ]; then
    WS_MODULE="hyprland/workspaces"; WS_KEY_FORMAT="{id}"; WIN_MODULE="hyprland/window"
  else
    WS_MODULE="sway/workspaces"; WS_KEY_FORMAT="{name}"; WIN_MODULE="sway/window"
  fi

  # Hyprland
  cat > "$CFG/hypr/hyprland.conf" <<'EOF'
# Wygenerowane przez bootstrap.sh — Hyprland headless + Material You
$mod = SUPER
source = @THEME@/hypr-colors.conf

monitor = HEADLESS-1, @MODE@, 0x0, 1@HDRSUFFIX@

general {
    gaps_in = 4
    gaps_out = 8
    border_size = 2
    layout = dwindle
    resize_on_border = true
    allow_tearing = true
}
decoration {
    rounding = 14
    active_opacity = 1.0
    inactive_opacity = 0.96
    blur {
        enabled = true
        size = 6
        passes = 2
        new_optimizations = true
        xray = false
    }
    shadow {
        enabled = true
        range = 12
        render_power = 3
        color = 0x66000000
    }
}
animations {
    enabled = true
    bezier = material, 0.05, 0.9, 0.1, 1.05
    animation = windows, 1, 5, material
    animation = windowsOut, 1, 4, default, popin 80%
    animation = workspaces, 1, 4, material
    animation = fade, 1, 7, default
}
input {
    kb_layout = us,pl
    kb_options = grp:alt_shift_toggle
    follow_mouse = 1
    sensitivity = 0
    numlock_by_default = true
}
misc {
    disable_hyprland_logo = true
    force_default_wallpaper = 0
    vfr = false
    focus_on_activate = true
}
env = XDG_CURRENT_DESKTOP,Hyprland
@HDRRENDER@
bind = $mod, Return, exec, @TERM@
bind = $mod, D, exec, @LAUNCH@
bind = $mod, Q, killactive,
bind = $mod, F, fullscreen, 0
bind = $mod, E, exit,
bind = $mod, left, movefocus, l
bind = $mod, right, movefocus, r
bind = $mod, up, movefocus, u
bind = $mod, down, movefocus, d
bind = $mod, 1, workspace, 1
bind = $mod, 2, workspace, 2
bind = $mod, 3, workspace, 3
bind = $mod, 4, workspace, 4
bind = $mod, 5, workspace, 5
bind = $mod, 6, workspace, 6
bind = $mod, 7, workspace, 7
bind = $mod, 8, workspace, 8
bind = $mod, 9, workspace, 9
bind = $mod SHIFT, 1, movetoworkspace, 1
bind = $mod SHIFT, 2, movetoworkspace, 2
bind = $mod SHIFT, 3, movetoworkspace, 3
bind = $mod SHIFT, 4, movetoworkspace, 4
bind = $mod SHIFT, 5, movetoworkspace, 5
EOF

  sed -i \
    -e "s|@THEME@|$(sed_escape "$THEME")|g" \
    -e "s|@MODE@|$(sed_escape "$MODE")|g" \
    -e "s|@HDRSUFFIX@|$(sed_escape "$HDR_SUFFIX")|g" \
    -e "s|@TERM@|$(sed_escape "$DESKTOP_TERM")|g" \
    -e "s|@LAUNCH@|$(sed_escape "$DESKTOP_LAUNCH")|g" \
    -e "s|@HDRRENDER@|$(sed_escape "$HDR_RENDER")|g" \
    "$CFG/hypr/hyprland.conf"

  # sway
  cat > "$CFG/sway/config" <<'EOF'
# Wygenerowane przez bootstrap.sh — sway headless + Material You
set $mod Mod4
include @THEME@/sway-colors.conf

output HEADLESS-1 resolution @MODE@Hz
output HEADLESS-1 scale 1
# tapetę ustawia streamhost-session (swaybg); ręcznie: swaybg -i <plik> -m fill
input * {
    xkb_layout us,pl
    xkb_options grp:alt_shift_toggle
}
default_border pixel 2
default_floating_border pixel 2
gaps inner 4
gaps outer 8
# pasek rysuje Waybar (warstwa layer-shell), swaybar nie jest uruchamiany
client.focused          $primary $primary $on_primary $tertiary $primary
client.focused_inactive $surface $surface $fg_dim $outline $surface
client.unfocused        $bg $bg $fg_dim $outline $bg
client.urgent           $error $error $on_primary $error $error
bindsym $mod+Return exec @TERM@
bindsym $mod+d exec @LAUNCH@
bindsym $mod+q kill
bindsym $mod+f fullscreen toggle
bindsym $mod+Shift+e exit
bindsym $mod+1 workspace number 1
bindsym $mod+2 workspace number 2
bindsym $mod+3 workspace number 3
bindsym $mod+4 workspace number 4
bindsym $mod+5 workspace number 5
bindsym $mod+6 workspace number 6
bindsym $mod+7 workspace number 7
bindsym $mod+8 workspace number 8
bindsym $mod+9 workspace number 9
bindsym $mod+Shift+1 move container to workspace number 1
bindsym $mod+Shift+2 move container to workspace number 2
bindsym $mod+Shift+3 move container to workspace number 3
bindsym $mod+Shift+4 move container to workspace number 4
bindsym $mod+Shift+5 move container to workspace number 5
for_window [app_id="wofi"] floating enable
for_window [app_id="fuzzel"] floating enable
EOF

  # Waybar (tekst zamiast ikon — nie wymaga Nerd Font)
  cat > "$CFG/waybar/config" <<'EOF'
{
  "layer": "top",
  "position": "top",
  "height": 36,
  "margin-top": 6,
  "margin-left": 8,
  "margin-right": 8,
  "spacing": 6,
  "modules-left": ["@WS@", "@WIN@"],
  "modules-center": ["clock"],
  "modules-right": ["cpu", "memory", "pulseaudio", "network", "battery", "tray"],
  "@WS@": {
    "format": "@WSFMT@",
    "on-click": "activate"
  },
  "@WIN@": {
    "format": "{title}",
    "max-length": 60
  },
  "clock": {
    "format": "{:%H:%M  %a %d.%m}",
    "tooltip-format": "{calendar}"
  },
  "cpu": { "format": "CPU {usage}%", "interval": 2 },
  "memory": { "format": "RAM {percentage}%", "interval": 3 },
  "pulseaudio": {
    "format": "VOL {volume}%",
    "format-muted": "MUTE",
    "on-click": "pactl set-sink-mute @DEFAULT_SINK@ toggle"
  },
  "network": {
    "format-wifi": "{essid}",
    "format-ethernet": "LAN",
    "format-disconnected": "offline",
    "tooltip-format": "{ipaddr}"
  },
  "battery": {
    "format": "BAT {capacity}%",
    "states": { "warning": 30, "critical": 15 }
  },
  "tray": { "spacing": 8 }
}
EOF

  sed -i -e "s|@WS@|$(sed_escape "$WS_MODULE")|g" \
         -e "s|@WSFMT@|$(sed_escape "$WS_KEY_FORMAT")|g" \
         -e "s|@WIN@|$(sed_escape "$WIN_MODULE")|g" \
         "$CFG/waybar/config"

  cat > "$CFG/wofi/config" <<'EOF'
show=drun
width=620
height=420
prompt=Szukaj
term=@TERM@
allow_images=true
image_size=28
insensitive=false
EOF
  sed -i -e "s|@TERM@|$(sed_escape "$DESKTOP_TERM")|g" "$CFG/wofi/config"

  if [ "$THEME_MODE" = dark ]; then GTK_PREFER=1; GTK_THEME=Adwaita-dark; else GTK_PREFER=0; GTK_THEME=Adwaita; fi
  cat > "$CFG/gtk-3.0/settings.ini" <<EOF
[Settings]
gtk-theme-name=$GTK_THEME
gtk-icon-theme-name=Adwaita
gtk-font-name=Inter 11
gtk-application-prefer-dark-theme=$GTK_PREFER
EOF
  cp "$CFG/gtk-3.0/settings.ini" "$CFG/gtk-4.0/settings.ini" 2>/dev/null || true

  # --- tapeta + paleta ------------------------------------------------------
  local WALL="$THEME/wallpaper.png" WALL_COPY="" WALL_EXT
  if [ -n "$WALLPAPER_SRC" ] && [ -f "$WALLPAPER_SRC" ]; then
    WALL_EXT="${WALLPAPER_SRC##*.}"
    WALL_COPY="$THEME/wallpaper.$WALL_EXT"
    cp -f "$WALLPAPER_SRC" "$WALL_COPY"
    WALL="$WALL_COPY"
    info "tapeta: $WALLPAPER_SRC"
  elif [ -n "$WALLPAPER_SRC" ]; then
    warn "tapeta $WALLPAPER_SRC nie istnieje — generuję gradient z palety"
  fi

  local TARGS=(--mode "$THEME_MODE" --out "$THEME")
  [ -n "$THEME_SEED" ] && TARGS+=(--seed "$THEME_SEED")
  [ -n "$WALL_COPY" ] && TARGS+=(--wallpaper "$WALL_COPY")
  [ -z "$WALL_COPY" ] && TARGS+=(--make-wallpaper "$WALL")
  if ! run_as_sh python3 "$HELPER_DIR/theme-material.py" "${TARGS[@]}" >>"$LOG" 2>&1; then
    warn "generator palety nie powiódł się — puste pliki motywu (domyślne kolory)"
    local f
    for f in hypr-colors.conf sway-colors.conf waybar.css wofi.css gtk.css foot.ini; do
      : > "$THEME/$f"
    done
    [ -f "$WALL" ] || : > "$WALL"
  fi

  ln -sfn "$THEME/waybar.css"   "$CFG/waybar/style.css"
  ln -sfn "$THEME/wofi.css"     "$CFG/wofi/style.css"
  ln -sfn "$THEME/gtk.css"      "$CFG/gtk-3.0/gtk.css"
  ln -sfn "$THEME/gtk.css"      "$CFG/gtk-4.0/gtk.css"
  ln -sfn "$THEME/foot.ini"     "$CFG/foot/foot.ini"
  chown -R "$SH_USER:$SH_USER" "$CFG"

  # sway basic @WALL@ w configu (podmiana po ustaleniu tapety)
  sed -i -e "s|@WALL@|$(sed_escape "$WALL")|g" \
         -e "s|@THEME@|$(sed_escape "$THEME")|g" \
         -e "s|@MODE@|$(sed_escape "$MODE")|g" \
         -e "s|@TERM@|$(sed_escape "$DESKTOP_TERM")|g" \
         -e "s|@LAUNCH@|$(sed_escape "$DESKTOP_LAUNCH")|g" \
         "$CFG/sway/config"

  # --- konfiguracja sesji + jednostka systemd -------------------------------
  mkdir -p /etc/streamhost
  {
    printf 'COMPOSITOR=%s\n' "$COMPOSITOR"
    printf 'MODE=%sx%s\n' "$RES_W" "$RES_H"
    printf 'REFRESH=%s\n' "$FPS_CFG"
    printf 'HDR=%s\n' "$([ "$WANT_HDR" -eq 1 ] && echo 1 || echo 0)"
    printf 'WALLPAPER=%q\n' "$WALL"
  } > /etc/streamhost/session.conf

  # seatd: bez dostawcy seat kompozytor nie utworzy backendu libinput, a tym
  # samym nie przeczyta wirtualnych myszy/klawiatur Sunshine z /dev/uinput.
  # Sama usługa systemowa sesji logind nie ma, więc logind tu nie pomoże.
  if have seatd; then
    cat > /etc/systemd/system/streamhost-seatd.service <<EOF
[Unit]
Description=Streamhost seatd (seat dla kompozytora Wayland)
After=systemd-udevd.service

[Service]
Type=simple
ExecStart=/usr/bin/env seatd -u $SH_USER
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    # nasz seatd, nie dystrybucyjny: socket /run/seatd.sock ma należeć do
    # użytkownika sesji, inaczej streamhost nie połączy się z libseat
    systemctl disable seatd.service >/dev/null 2>&1 || true
    info "seatd: jednostka streamhost-seatd (socket dla $SH_USER)"
  else
    warn "seatd niedostępny w repo dystrybucji — input w Wayland może nie działać (obraz tak)"
  fi

  cat > /etc/systemd/system/streamhost-compositor.service <<EOF
[Unit]
Description=Streamhost Wayland compositor (headless, $COMPOSITOR)
After=systemd-udevd.service streamhost-seatd.service
Wants=streamhost-seatd.service
Before=sunshine.service

[Service]
Type=simple
User=$SH_USER
Group=$SH_USER
Environment=HOME=$SH_HOME
Environment=XDG_RUNTIME_DIR=$SH_RUN
Environment=XDG_SESSION_TYPE=wayland
Environment=XDG_CURRENT_DESKTOP=$([ "$COMPOSITOR" = hyprland ] && echo Hyprland || echo sway)
ExecStartPre=+/bin/mkdir -p $SH_RUN
ExecStartPre=+/bin/chown $SH_USER:$SH_USER $SH_RUN
ExecStartPre=+/bin/chmod 700 $SH_RUN
ExecStart=/usr/local/bin/streamhost-session --compositor $COMPOSITOR
Restart=always
RestartSec=3
KillMode=mixed

[Install]
WantedBy=multi-user.target
EOF

  if [ "$WANT_HDR" -eq 1 ]; then
    if [ "$COMPOSITOR" = hyprland ]; then
      info "HDR: Hyprland dostaje bitdepth=10; HDR zależy też od capture (wlr) i klienta"
    else
      warn "HDR: sway nie ma przełącznika 10-bit — strumień będzie SDR (wybierz Hyprland na distro, gdzie jest)"
    fi
  fi
}

# =============================================================================
#  4/11 Wyświetlanie: Xorg headless (domyślnie) albo Wayland (--desktop)
# =============================================================================
log "4/11 Wyświetlanie ($DISPLAY_MODE)"
RES_W="${RESOLUTION%x*}"; RES_H="${RESOLUTION#*x}"
if [ -z "$RESOLUTION" ]; then RES_W=1920; RES_H=1080
else
  case "$RES_W$RES_H" in *[!0-9]*|"") die "--resolution musi być w formacie WxH, np. 2560x1440 (dostałem: $RESOLUTION)" ;; esac
fi
FPS_CFG="${TARGET_FPS:-60}"

if [ "$DISPLAY_MODE" = wayland ]; then
  setup_wayland_desktop
else

# Kontener bez systemd uruchamia Xvfb i Sunshine jako użytkownik streamhost
# (XTest + sesyjny PipeWire w /run/streamhost), więc użytkownik musi istnieć
# również na ścieżce X11. Wcześniej tworzyła go tylko gałąź Wayland.
if [ "$PROFILE" = container ] && [ "$HAS_SYSTEMD" -eq 0 ]; then
  if ! id "$SH_USER" >/dev/null 2>&1; then
    useradd -r -m -d "$SH_HOME" -s /bin/bash "$SH_USER" \
      || die "nie udało się utworzyć użytkownika $SH_USER"
    info "utworzono użytkownika $SH_USER ($SH_HOME)"
  fi
  install -d -o "$SH_USER" -g "$SH_USER" -m 0750 "$SH_HOME"
  for grp in video render input audio; do
    getent group "$grp" >/dev/null 2>&1 || groupadd -f "$grp" 2>/dev/null || true
    usermod -aG "$grp" "$SH_USER" 2>/dev/null || true
  done
  install -d -o "$SH_USER" -g "$SH_USER" -m 0700 "$SH_RUN"
fi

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
fi

# =============================================================================
#  5/11 Dźwięk (wirtualny sink = źródło przechwytywane przez Sunshine)
# =============================================================================
log "5/11 Dźwięk"
AUDIO_SERVICE=""
if [ "$DISPLAY_MODE" = wayland ]; then
  # W Waylandzie audio żyje w sesji użytkownika (PipeWire), nie w systemowym
  # PulseAudio roota — inaczej Sunshine (też user) nie widzi źródeł.
  if pkg_has pipewire; then
    PW_PKG="$(pkg_role pipewire-pulse pipewire-pulse pipewire-audio 2>/dev/null || true)"
    [ -n "$PW_PKG" ] && pkg_install "$PW_PKG" || true
    WP_PKG="$(pkg_role wireplumber wireplumber pipewire-media-session 2>/dev/null || true)"
    [ -n "$WP_PKG" ] && pkg_install "$WP_PKG" || true
    info "audio: PipeWire + wirtualny sink uruchomi streamhost-session"
  else
    warn "audio: brak PipeWire w repo — dźwięk może nie działać w sesji Wayland"
  fi
else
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
    warn "audio: brak systemowego serwera audio w kontenerze — sinki Sunshine utworzy streamhost-audio.sh przy starcie (streamhost-start.sh)"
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
SUNSHINE_USER=root
SUNSHINE_HOME=/root
SUNSHINE_AS_SH=0
if [ "$DISPLAY_MODE" = wayland ] || { [ "$PROFILE" = container ] && [ "$HAS_SYSTEMD" -eq 0 ]; }; then
  SUNSHINE_AS_SH=1
  SUNSHINE_USER="$SH_USER"
  SUNSHINE_HOME="$SH_HOME"
fi
SUNSHINE_CFG="$SUNSHINE_HOME/.config/sunshine"
SUNSHINE_PASS_FILE="$SUNSHINE_HOME/.sunshine_webui_pass"
mkdir -p "$SUNSHINE_CFG"

CAPTURE_CFG=""
OUTPUT_CFG=""
if [ "$DISPLAY_MODE" = wayland ]; then
  CAPTURE_CFG="wlr"                 # wlr-screencopy (Hyprland/sway)
  OUTPUT_CFG="output_name = HEADLESS-1"
else
  CAPTURE_CFG="x11"
fi

# HDR: Main10/Main10 dla HEVC i AV1 (3 = Main + Main10; 1 znaczy "NIE reklamuj")
HDR_CFG=""
[ "$WANT_HDR" -eq 1 ] && HDR_CFG="hevc_mode = 3
av1_mode = 3
"
cat > "$SUNSHINE_CFG/sunshine.conf" <<EOF
# Sunshine — generowane przez bootstrap.sh
address_family = ipv4
port = 47989
origin_web_ui_allowed = wan
channels = 1
${ENCODER:+encoder = $ENCODER}
${CAPTURE_CFG:+capture = $CAPTURE_CFG}
${OUTPUT_CFG}
minimum_fps_target = 0
${HDR_CFG}max_bitrate = 150000
# Web UI przez Tailscale/LAN wymaga jawnego origin (ochrona CSRF Sunshine).
# Bootstrap dopisze adres IP Tailscale na końcu instalacji (sekcja 11/11).
csrf_allowed_origins = https://localhost:47990
EOF

# Sunshine (GBM) szuka sztywno /dev/dri/renderD128 — w kontenerach i na
# niektórych maszynach GPU jest jako renderD129+. Bez symlinku GBM pada i
# Moonlight pokazuje czarny ekran mimo poprawnego capture wlr.
if [ "$DISPLAY_MODE" = wayland ] && [ -e /dev/dri ] && [ ! -e /dev/dri/renderD128 ]; then
  for rn in /dev/dri/renderD*; do
    [ -e "$rn" ] || continue
    ln -sf "$rn" /dev/dri/renderD128 2>/dev/null && info "DRM: symlink renderD128 -> $(basename "$rn") (fix GBM dla Sunshine)"
    break
  done
fi

if [ "$DISPLAY_MODE" = wayland ]; then
  TERM_APP_CMD="$DESKTOP_TERM"
  GAME_HOME="$SUNSHINE_HOME"
else
  TERM_APP_CMD="xterm -geometry 120x35 -fa Monospace -fs 12"
  GAME_HOME=/root
fi

# Sunshine nie uruchamia polecenia złożonego z `cd ... && ...` — kończy je
# błędem „Permission denied”. Xonotic wymaga katalogu gry, więc wystawiamy
# prosty launcher i wskazujemy go w apps.json.
XONOTIC_LAUNCH="$GAME_HOME/xonotic-launch.sh"
cat > "$XONOTIC_LAUNCH" <<EOF
#!/usr/bin/env bash
cd "$GAME_HOME/Xonotic" || exit 1
exec ./xonotic-linux64-sdl +r_fullscreen 1 +vid_vsync 0
EOF
chmod 0755 "$XONOTIC_LAUNCH"
if [ "$DISPLAY_MODE" = wayland ]; then
  chown "$SH_USER:$SH_USER" "$XONOTIC_LAUNCH" 2>/dev/null || true
fi

if [ ! -f "$SUNSHINE_CFG/apps.json" ]; then
cat > "$SUNSHINE_CFG/apps.json" <<EOF
{
  "env": { "PATH": "\$(PATH):\$(HOME)/.local/bin" },
  "apps": [
    { "name": "Desktop", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }] },
    { "name": "Terminal", "cmd": "$TERM_APP_CMD", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }] },
    { "name": "Test Pattern (1080p60)", "cmd": "ffplay -f lavfi -i testsrc2=size=1920x1080:rate=60 -fs", "image-path": "desktop.png" },
    { "name": "Xonotic", "cmd": "$XONOTIC_LAUNCH", "image-path": "desktop.png",
      "prep-cmd": [{ "do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset" }] },
    { "name": "Steam Big Picture", "detached": ["setsid steam steam://open/bigpicture"], "image-path": "steam.png" }
  ]
}
EOF
fi

# Migracja istniejących instalacji: starsze wersje wpisywały w apps.json
# polecenie `cd ... && ...`, którego Sunshine nie uruchamia. Podmień je na
# launcher bez ingerowania w pozostałe aplikacje użytkownika.
if [ -f "$SUNSHINE_CFG/apps.json" ]; then
  if ! SUNSHINE_APPS="$SUNSHINE_CFG/apps.json" XONOTIC_LAUNCH="$XONOTIC_LAUNCH" python3 - <<'PYJSON'
import json, os
p = os.environ["SUNSHINE_APPS"]
try:
    with open(p) as f:
        data = json.load(f)
except Exception:
    raise SystemExit(0)
for app in data.get("apps", []):
    if app.get("name") == "Xonotic":
        app["cmd"] = os.environ["XONOTIC_LAUNCH"]
with open(p, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYJSON
  then
    warn "nie udało się zmigrować wpisu Xonotic w $SUNSHINE_CFG/apps.json — popraw go ręcznie"
  fi
  if [ "$SUNSHINE_AS_SH" -eq 1 ]; then
    chown "$SUNSHINE_USER:$SUNSHINE_USER" "$SUNSHINE_CFG/apps.json" 2>/dev/null || true
  fi
fi

# dynamiczna rozdzielczość: skrypt wołany przez Sunshine z SUNSHINE_CLIENT_*
SRC_SM="$(dirname "$0")/scripts/stream-mode.sh"
if [ -f "$SRC_SM" ]; then
  install -m 0755 "$SRC_SM" /usr/local/bin/stream-mode.sh
else
  curl -fsSL --max-time 60 -o /usr/local/bin/stream-mode.sh \
    "$REPO_RAW/scripts/stream-mode.sh" \
    && chmod 0755 /usr/local/bin/stream-mode.sh \
    || warn "brak stream-mode.sh (lokalnie i z repo) — dynamiczna rozdzielczość wyłączona"
fi

add_gm_apps() {
  [ -d /opt/gravitymark ] || return 0
  SUNSHINE_APPS="$SUNSHINE_CFG/apps.json" python3 - <<'PYJSON'
import json, os
p=os.environ.get("SUNSHINE_APPS", "/root/.config/sunshine/apps.json")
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

if [ "$DISPLAY_MODE" = wayland ]; then
  # Sunshine jako użytkownik sesji: dostęp do Waylanda, PipeWire i /dev/uinput
  # bez roota. Wrapper czeka na session.env (kompozytor pisze je po starcie).
  cat > /usr/local/bin/streamhost-sunshine <<'EOS'
#!/usr/bin/env bash
set -Eeuo pipefail
RUNDIR="${XDG_RUNTIME_DIR:-/run/streamhost}"
for _ in $(seq 1 150); do [ -s "$RUNDIR/session.env" ] && break; sleep 0.2; done
if [ -r "$RUNDIR/session.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$RUNDIR/session.env"
  set +a
fi
export XDG_RUNTIME_DIR="$RUNDIR"
export PULSE_COOKIE=/dev/null
exec sunshine "$@"
EOS
  chmod 0755 /usr/local/bin/streamhost-sunshine

  cat > /etc/systemd/system/sunshine.service <<EOF
[Unit]
Description=Sunshine game stream host (Wayland, $COMPOSITOR)
After=streamhost-compositor.service network-online.target
Requires=streamhost-compositor.service
# PartOf: restart kompozytora (np. awaria i Restart=always) restartuje też
# Sunshine — inaczej Sunshine trzyma nieaktualne WAYLAND_DISPLAY/SWAYSOCK
# ze starej sesji i Moonlight nie może się połączyć mimo żywych portów.
PartOf=streamhost-compositor.service
Wants=network-online.target

[Service]
Type=simple
User=$SH_USER
Group=$SH_USER
Environment=HOME=$SH_HOME
Environment=XDG_RUNTIME_DIR=$SH_RUN
Environment=XDG_SESSION_TYPE=wayland
ExecStart=/usr/local/bin/streamhost-sunshine
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  chown -R "$SH_USER:$SH_USER" "$SUNSHINE_CFG"
elif [ "$SUNSHINE_AS_SH" -eq 1 ]; then
  # Kontener X11 bez systemd (Xvfb :99) — Sunshine działa jako streamhost.
  chown -R "$SH_USER:$SH_USER" "$SUNSHINE_CFG" 2>/dev/null || true
else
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
# Sinki Sunshine (stereo/5.1/7.1) na systemowym PulseAudio — wstępne
# utworzenie omija odmowy module-load i daje spatial audio od razu.
ExecStartPre=/usr/local/bin/streamhost-audio.sh --sinks-only
ExecStart=/usr/bin/dbus-run-session -- /usr/bin/sunshine
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
fi

# =============================================================================
#  7/11 Uprawnienia /dev/uinput
# =============================================================================
log "7/11 Uprawnienia /dev/uinput"
# ZAWSZE instaluj własną regułę (niezależnie od reguły Sunshine): w trybie
# Wayland Sunshine działa jako streamhost — bez GROUP=input/MODE=0660 nie
# otworzy /dev/uinput i nie utworzy wirtualnej myszy/klawiatury (obraz jest,
# input martwy). Sama reguła Sunshine z TAG+="uaccess" nie wystarcza dla
# usługi systemowej bez sesji logind. Plik w /etc wygrywa z /usr/lib.
mkdir -p /etc/udev/rules.d
cat > /etc/udev/rules.d/60-uinput-streaming.rules <<'EOF'
KERNEL=="uinput", SUBSYSTEM=="misc", OPTIONS+="static_node=uinput", GROUP="input", MODE="0660", TAG+="uaccess"
KERNEL=="uhid", GROUP="input", MODE="0660", TAG+="uaccess"
EOF
if have udevadm; then
  udevadm control --reload-rules 2>/dev/null || true
  udevadm trigger --subsystem-match=misc 2>/dev/null || true
  udevadm trigger --subsystem-match=uhid 2>/dev/null || true
fi
# Belt & suspenders: node mógł powstać przed regułą i trigger nie zawsze go
# poprawia (szczególnie w kontenerze bez demona udev) — ustaw wprost.
if [ -e /dev/uinput ] && getent group input >/dev/null 2>&1; then
  chgrp input /dev/uinput 2>/dev/null || true
  chmod 0660 /dev/uinput 2>/dev/null || true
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
# Helpery runtime niezależne od trybu wyświetlania: audio (PipeWire +
# sinki Sunshine stereo/5.1/7.1) oraz minimalny watcher SNI dla traya
# Sunshine w trybie X11. Instalowane miękko (awaria pobierania = ostrzeżenie,
# nie śmierć instalacji) — w przeciwieństwie do fetch_helper.
for _helper in streamhost-audio.sh streamhost-sni.py; do
  if [ -f "$(dirname "$0")/scripts/$_helper" ]; then
    install -m 0755 "$(dirname "$0")/scripts/$_helper" "/usr/local/bin/$_helper" \
      || warn "helper $_helper nie zainstalował się"
  elif curl -fsSL --max-time 90 -o "/usr/local/bin/$_helper" \
        "$REPO_RAW/scripts/$_helper" && chmod 0755 "/usr/local/bin/$_helper"; then
    info "helper $_helper pobrany"
  else
    warn "helper $_helper niedostępny — audio/tray mogą działać niepełnie (ponów instalację)"
  fi
done

log "10/11 Start usług"
if [ "$HAS_SYSTEMD" -eq 1 ]; then
  systemctl daemon-reload
  if [ "$DISPLAY_MODE" = wayland ]; then
    [ -f /etc/systemd/system/streamhost-seatd.service ] && systemctl enable --now streamhost-seatd.service
    systemctl enable --now streamhost-compositor.service
    # kompozytor pisze session.env dopiero po utworzeniu wyjścia
    for _ in $(seq 1 60); do [ -s "$SH_RUN/session.env" ] && break; sleep 0.5; done
    systemctl enable --now sunshine.service
    for _ in $(seq 1 40); do [[ "$(ss -tln 2>/dev/null)" == *:47989* ]] && break; sleep 0.5; done
    systemctl is-active streamhost-compositor sunshine 2>/dev/null || true
  else
    systemctl enable --now xorg-headless.service openbox.service
    [ -n "$AUDIO_SERVICE" ] && systemctl enable --now "$AUDIO_SERVICE"
    systemctl enable --now sunshine.service
    for _ in $(seq 1 30); do [[ "$(ss -tln 2>/dev/null)" == *:47989* ]] && break; sleep 0.5; done
    [ "$WANT_HDR" -eq 1 ] && warn "HDR żądany, ale X11 headless go nie obsługuje — strumień będzie SDR (szczegóły: docs/ROADMAP-NONVM.md)"
    systemctl is-active xorg-headless openbox sunshine 2>/dev/null || true
    [ -n "$AUDIO_SERVICE" ] && systemctl is-active "$AUDIO_SERVICE" 2>/dev/null || true
  fi
else
  # brak systemd (kontener) — generujemy start/stop zamiast unitów
  if [ "$DISPLAY_MODE" = wayland ]; then
    cat > /usr/local/bin/streamhost-start.sh <<'EOS'
#!/usr/bin/env bash
# Start bez systemd (kontener): kompozytor Wayland + Sunshine jako __SH_USER__
set -u
RUNDIR=/run/streamhost
mkdir -p "$RUNDIR"
chown __SH_USER__:__SH_USER__ "$RUNDIR" 2>/dev/null || true
chmod 700 "$RUNDIR"
# seatd (best-effort): w kontenerze bez VT aktywacja seat zwykle się nie uda,
# a sesja przejdzie wtedy na sam headless (z ostrzeżeniem w session.log)
if command -v seatd >/dev/null 2>&1 && ! pgrep -x seatd >/dev/null; then
  setsid seatd -u __SH_USER__ >/var/log/seatd.log 2>&1 &
fi
if ! pgrep -u __SH_USER__ -f streamhost-session >/dev/null; then
  runuser -u __SH_USER__ -- env HOME=__SH_HOME__ XDG_RUNTIME_DIR="$RUNDIR" \
    setsid /usr/local/bin/streamhost-session --compositor __COMPOSITOR__ \
    >>/var/log/streamhost-session.log 2>&1 &
fi
for _ in $(seq 1 120); do [ -s "$RUNDIR/session.env" ] && break; sleep 0.5; done
if ! pgrep -u __SH_USER__ -x sunshine >/dev/null; then
  runuser -u __SH_USER__ -- env HOME=__SH_HOME__ XDG_RUNTIME_DIR="$RUNDIR" \
    setsid /usr/local/bin/streamhost-sunshine >>/var/log/sunshine.log 2>&1 &
fi
for _ in $(seq 1 40); do [[ "$(ss -tln 2>/dev/null)" == *:47989* ]] && break; sleep 0.5; done
echo "streamhost: wayland=$([ -S "$RUNDIR/wayland-1" ] && echo ok || echo fail) sunshine=$(pgrep -u __SH_USER__ -x sunshine >/dev/null && echo ok || echo fail)"
EOS
    cat > /usr/local/bin/streamhost-stop.sh <<'EOS'
#!/usr/bin/env bash
pkill -u __SH_USER__ -x sunshine 2>/dev/null || true
pkill -u __SH_USER__ -f streamhost-session 2>/dev/null || true
pkill -u __SH_USER__ -x waybar 2>/dev/null || true
pkill -u __SH_USER__ -x swaybg 2>/dev/null || true
pkill -u __SH_USER__ -x mako 2>/dev/null || true
pkill -u __SH_USER__ -x Hyprland 2>/dev/null || true
pkill -u __SH_USER__ -x sway 2>/dev/null || true
pkill -x seatd 2>/dev/null || true
echo "streamhost: zatrzymane"
EOS
    sed -i -e "s|__SH_USER__|$SH_USER|g" -e "s|__SH_HOME__|$SH_HOME|g" \
           -e "s|__COMPOSITOR__|$COMPOSITOR|g" \
           /usr/local/bin/streamhost-start.sh /usr/local/bin/streamhost-stop.sh
  else
    cat > /usr/local/bin/streamhost-start.sh <<'EOS'
#!/usr/bin/env bash
# Start bez systemd (kontener): Xvfb + audio (PipeWire) + openbox + Sunshine
# Dlaczego Xvfb, a nie Xorg dummy? Xorg wymaga VT/roota i w Dockerze zwykle
# nie wstaje; Xvfb to czysty userspace. Input w sesji X11 Sunshine wstrzykuje
# przez XTest (protokół X) — bez /dev/uinput, bez /dev/input i bez seatd,
# więc działa także tam, gdzie kontener blokuje evdev (seccomp/cgroup).
set -u
RUNDIR=/run/streamhost
mkdir -p "$RUNDIR" /tmp/.X11-unix
chown __SH_USER__:__SH_USER__ "$RUNDIR" 2>/dev/null || true
chmod 700 "$RUNDIR"

DISPLAYNUM=99
if command -v Xvfb >/dev/null 2>&1; then
  DISPLAY=":$DISPLAYNUM"
  pgrep -f "Xvfb :$DISPLAYNUM" >/dev/null || \
    runuser -u __SH_USER__ -- env HOME=__SH_HOME__ XDG_RUNTIME_DIR="$RUNDIR" \
      setsid Xvfb ":$DISPLAYNUM" -screen 0 __RES_W__x__RES_H__x24 -nolisten tcp \
      >>/var/log/xvfb.log 2>&1 &
else
  # Fallback legacy: Xorg :0 jako root (może nie wstać bez VT).
  DISPLAY=":0"; DISPLAYNUM=0
  pgrep -f 'Xorg :0' >/dev/null || { setsid /usr/lib/xorg/Xorg :0 -config /etc/X11/xorg.conf -logfile /var/log/Xorg.0.log -nolisten tcp >/dev/null 2>&1 & }
fi
for _ in $(seq 1 40); do [ -e "/tmp/.X11-unix/X$DISPLAYNUM" ] && break; sleep 0.5; done
export DISPLAY

# Audio sesji użytkownika: D-Bus + PipeWire + sinki Sunshine (stereo/5.1/7.1)
if [ -x /usr/local/bin/streamhost-audio.sh ]; then
  runuser -u __SH_USER__ -- env HOME=__SH_HOME__ XDG_RUNTIME_DIR="$RUNDIR" \
    /usr/local/bin/streamhost-audio.sh >>/var/log/streamhost-audio.log 2>&1 || true
fi
DBUS_ADDR="$(cat "$RUNDIR/dbus.addr" 2>/dev/null || true)"

# Minimalny StatusNotifierWatcher: tray Qt Sunshine nie może zabić procesu
if [ -x /usr/local/bin/streamhost-sni.py ] && ! pgrep -u __SH_USER__ -f streamhost-sni.py >/dev/null; then
  runuser -u __SH_USER__ -- env HOME=__SH_HOME__ XDG_RUNTIME_DIR="$RUNDIR" \
    DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
    setsid python3 /usr/local/bin/streamhost-sni.py >>/var/log/streamhost-sni.log 2>&1 &
fi

runuser -u __SH_USER__ -- env HOME=__SH_HOME__ DISPLAY="$DISPLAY" xsetroot -solid '#1b1b24' >/dev/null 2>&1 || true
pgrep -u __SH_USER__ -x openbox >/dev/null || \
  runuser -u __SH_USER__ -- env HOME=__SH_HOME__ DISPLAY="$DISPLAY" XDG_RUNTIME_DIR="$RUNDIR" \
    setsid openbox >>/var/log/openbox.log 2>&1 &

# Sunshine jako użytkownik sesji: input XTest i audio PipeWire bez roota
if ! pgrep -u __SH_USER__ -x sunshine >/dev/null; then
  runuser -u __SH_USER__ -- env HOME=__SH_HOME__ XDG_RUNTIME_DIR="$RUNDIR" DISPLAY="$DISPLAY" \
    DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
    PULSE_SERVER="unix:$RUNDIR/pulse/native" PULSE_COOKIE=/dev/null \
    setsid sunshine >>/var/log/sunshine.log 2>&1 &
fi
for _ in $(seq 1 40); do [[ "$(ss -tln 2>/dev/null)" == *:47989* ]] && break; sleep 0.5; done
echo "streamhost: X=$DISPLAYNUM($([ -e "/tmp/.X11-unix/X$DISPLAYNUM" ] && echo ok || echo fail)) sunshine=$(pgrep -u __SH_USER__ -x sunshine >/dev/null && echo ok || echo fail)"
EOS
    cat > /usr/local/bin/streamhost-stop.sh <<'EOS'
#!/usr/bin/env bash
pkill -u __SH_USER__ -x sunshine 2>/dev/null || true
pkill -u __SH_USER__ -x openbox 2>/dev/null || true
pkill -u __SH_USER__ -f streamhost-sni.py 2>/dev/null || true
pkill -u __SH_USER__ -f 'Xvfb :99' 2>/dev/null || true
pkill -f 'Xorg :0' 2>/dev/null || true
echo "streamhost: zatrzymane"
EOS
    sed -i -e "s|__SH_USER__|$SH_USER|g" -e "s|__SH_HOME__|$SH_HOME|g" \
           -e "s|__RES_W__|$RES_W|g" -e "s|__RES_H__|$RES_H|g" \
           /usr/local/bin/streamhost-start.sh /usr/local/bin/streamhost-stop.sh
  fi
  chmod 0755 /usr/local/bin/streamhost-start.sh /usr/local/bin/streamhost-stop.sh
  /usr/local/bin/streamhost-start.sh || warn "start bez systemd nie powiódł się"
fi

# =============================================================================
#  11/11 Weryfikacja + kredencjały
# =============================================================================
log "11/11 Weryfikacja"
VERIFY_DISPLAY=:0
if [ "$DISPLAY_MODE" = wayland ]; then
  if [ -s "$SH_RUN/session.env" ]; then
    # shellcheck disable=SC1090
    . "$SH_RUN/session.env"
    info "Wayland: $WAYLAND_DISPLAY (kompozytor: ${COMPOSITOR:-?})"
    if [ "${COMPOSITOR:-}" = hyprland ] && have hyprctl; then
      run_as_sh hyprctl monitors 2>/dev/null | head -4 || warn "hyprctl nie odpowiada — patrz /run/streamhost/session.log"
    elif [ "${COMPOSITOR:-}" = sway ] && have swaymsg; then
      run_as_sh swaymsg -t get_outputs -r 2>/dev/null | python3 -c \
        'import json,sys; [print("%s %sx%s@%s" % (o["name"], o["current_mode"]["width"], o["current_mode"]["height"], o["current_mode"]["refresh"]//1000)) for o in json.load(sys.stdin)]' \
        2>/dev/null || warn "swaymsg nie odpowiada — patrz /run/streamhost/session.log"
    fi
  else
    warn "sesja Wayland nie zapisała $SH_RUN/session.env — sprawdź /run/streamhost/session.log"
  fi
else
  if [ "$PROFILE" = container ] && [ "$HAS_SYSTEMD" -eq 0 ] && have Xvfb; then
    VERIFY_DISPLAY=:99
  fi
  DISPLAY="$VERIFY_DISPLAY" xdpyinfo 2>/dev/null | grep -E 'dimensions|depth of root' || warn "X nie odpowiada ($VERIFY_DISPLAY) — sprawdź /var/log/xvfb.log / Xorg.0.log"
  DISPLAY="$VERIFY_DISPLAY" glxinfo -B 2>/dev/null | grep -E 'OpenGL renderer|OpenGL version' || warn "brak akceleracji GL"
fi
ss -tlnp 2>/dev/null | grep -E '4798|4799' | awk '{print "listen:", $4}' || true
have tailscale && { tailscale ip -4 2>/dev/null || true; }
# CSRF: Web UI Sunshine odrzuca originy spoza listy — dopisz IP Tailscale, żeby
# https://<tailscale-ip>:47990 działało bez ręcznej edycji configu po instalacji.
if have tailscale; then
  TS_IP="$(tailscale ip -4 2>/dev/null | head -1 || true)"
  if [ -n "$TS_IP" ] && [ -f "$SUNSHINE_CFG/sunshine.conf" ]; then
    ORIGIN="https://$TS_IP:47990"
    if ! grep -q "csrf_allowed_origins.*$TS_IP" "$SUNSHINE_CFG/sunshine.conf" 2>/dev/null; then
      # dopisz jako dodatkowy origin (Sunshine akceptuje wiele linii / przecinki)
      sed -i "s|^csrf_allowed_origins = .*|&\ncsrf_allowed_origins = $ORIGIN|" "$SUNSHINE_CFG/sunshine.conf" 2>/dev/null || true
      chown "$SUNSHINE_USER:$SUNSHINE_USER" "$SUNSHINE_CFG/sunshine.conf" 2>/dev/null || true
      info "CSRF: dodano origin Web UI $ORIGIN do sunshine.conf"
    fi
  fi
fi
have opencode && echo "opencode: $(opencode --version 2>/dev/null)"

if [ ! -f "$SUNSHINE_CFG/sunshine_state.json" ]; then
  WEBUI_USER="${WEBUI_USER:-admin}"
  WEBUI_PASS="${WEBUI_PASS:-$(head -c9 /dev/urandom | base64 | tr -d '/+=')}"
  if [ "$DISPLAY_MODE" = wayland ]; then
    run_as_sh /usr/local/bin/streamhost-sunshine --creds "$WEBUI_USER" "$WEBUI_PASS" 2>/dev/null || true
  elif [ "$SUNSHINE_AS_SH" -eq 1 ]; then
    runuser -u "$SH_USER" -- env HOME="$SH_HOME" XDG_RUNTIME_DIR="$SH_RUN" \
      DISPLAY="$VERIFY_DISPLAY" sunshine --creds "$WEBUI_USER" "$WEBUI_PASS" 2>/dev/null || true
  else
    DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/0 sunshine --creds "$WEBUI_USER" "$WEBUI_PASS" 2>/dev/null || true
  fi
  printf '%s\n' "$WEBUI_PASS" > "$SUNSHINE_PASS_FILE"
  chmod 600 "$SUNSHINE_PASS_FILE"
  chown "$SUNSHINE_USER:$SUNSHINE_USER" "$SUNSHINE_PASS_FILE" 2>/dev/null || true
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

if [ "$WITH_XONOTIC" -eq 1 ] && [ ! -d "$GAME_HOME/Xonotic" ]; then
  info "Xonotic (darmowa gra do testu 1080p60)"
  curl -fsSL --max-time 900 -o "$GAME_HOME/xonotic.zip" https://dl.xonotic.org/xonotic-0.8.6.zip \
    && unzip -q "$GAME_HOME/xonotic.zip" -d "$GAME_HOME" && rm -f "$GAME_HOME/xonotic.zip"
  [ "$DISPLAY_MODE" = wayland ] && chown -R "$SH_USER:$SH_USER" "$GAME_HOME/Xonotic" 2>/dev/null || true
fi

log "GOTOWE"
cat <<'EOT'

Parowanie klienta:
  1) Moonlight -> Add PC -> <tailscale-ip-host>  (PIN pojawi się w Moonlight)
  2) na hoście:
     ./scripts/pair-client.sh 1234 klient
     (skrypt sam znajdzie hasło web UI: /root albo /home/streamhost)
  3) w Moonlight: dopasuj rozdzielczość/FPS do klienta — resztą zajmie się stream-mode.sh

Uwaga: to maszyna płatna za godzinę — po testach ZTERMINUJ instancję.
EOT
