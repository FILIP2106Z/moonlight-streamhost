#!/usr/bin/env bash
# =============================================================================
#  streamhost-apps.sh — instalator aplikacji dla trybu Docker
# =============================================================================
#  Użycie:
#    streamhost-apps.sh status <steam|prism>
#    streamhost-apps.sh install <steam|prism>
#    streamhost-apps.sh register                      # odtwórz wpisy w apps.json
#
#  Instaluje aplikacje w kontenerze (Ubuntu 24.04), tworzy launchery działające
#  jako użytkownik streamhost (Xvfb :99 + PipeWire) i dopisuje wpisy do
#  ~/.config/sunshine/apps.json, żeby były widoczne w Moonlight.
#  Skrypt jest idempotentny i przeznaczony do wywołania przez panel WWW.
# =============================================================================
set -Eeuo pipefail

SH_USER="${STREAMHOST_USER:-streamhost}"
SH_HOME="${STREAMHOST_USER_HOME:-/home/streamhost}"
RUNDIR="${STREAMHOST_RUN_DIR:-/run/streamhost}"
DISPLAY_NUM="${STREAMHOST_DISPLAY:-:99}"
SUNSHINE_HOME="${STREAMHOST_SUNSHINE_HOME:-$SH_HOME}"
SUNSHINE_CFG="$SUNSHINE_HOME/.config/sunshine"
LAUNCHER_DIR="${STREAMHOST_LAUNCHER_DIR:-/usr/local/bin}"
PRISM_DIR="${STREAMHOST_PRISM_DIR:-$SH_HOME/apps/prismlauncher}"
STEAM_DEB_URL="${STREAMHOST_STEAM_DEB_URL:-https://repo.steampowered.com/steam/archive/stable/steam_latest.deb}"
PRISM_FALLBACK_VERSION="${STREAMHOST_PRISM_FALLBACK_VERSION:-12.0.0}"
LOCK_FILE="${STREAMHOST_APPS_LOCK:-/var/lock/streamhost-apps.lock}"
START_SCRIPT="${STREAMHOST_START_SCRIPT:-/usr/local/bin/streamhost-start.sh}"

log() { printf '[apps] %s\n' "$*"; }
die() { printf '[apps] BŁĄD: %s\n' "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

as_streamhost() {
  if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
    if have runuser; then
      runuser -u "$SH_USER" -- env HOME="$SH_HOME" "$@"
    else
      su -s /bin/bash "$SH_USER" -c "$(printf '%q ' "$@")"
    fi
  else
    env HOME="$SH_HOME" "$@"
  fi
}

fix_owner() {
  [ -e "$1" ] || return 0
  if [ "$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
    chown -R "$SH_USER:$SH_USER" "$1" 2>/dev/null || true
  fi
}

lock_install() {
  mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
  if have flock; then
    exec 9>"$LOCK_FILE"
    if ! flock -w 3600 9; then
      die "inna instalacja trwa zbyt długo (blokada $LOCK_FILE)"
    fi
  fi
}

apt_prepare() {
  have apt-get || die "ten instalator wymaga Ubuntu/Debian (brak apt-get)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
}

ensure_multiverse() {
  # Ubuntu 24.04 używa deb822 (/etc/apt/sources.list.d/ubuntu.sources).
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    sed -i -E 's/^Components: .*/Components: main restricted universe multiverse/' \
      /etc/apt/sources.list.d/ubuntu.sources 2>/dev/null || true
  elif [ -f /etc/apt/sources.list ]; then
    if ! grep -qE '^deb .* multiverse' /etc/apt/sources.list 2>/dev/null; then
      sed -i -E 's/^(deb .* (main|universe).*)$/\1 multiverse/' /etc/apt/sources.list 2>/dev/null || true
    fi
  fi
}

write_launcher() {
  local name="$1" cmd="$2"
  mkdir -p "$LAUNCHER_DIR"
  cat > "$LAUNCHER_DIR/streamhost-app-$name" <<EOF
#!/usr/bin/env bash
# Wygenerowane przez streamhost-apps.sh — uruchamia $name w sesji X11 hosta.
set -Eeuo pipefail
export HOME="$SH_HOME"
export DISPLAY="\${DISPLAY:-$DISPLAY_NUM}"
export XDG_RUNTIME_DIR="\${XDG_RUNTIME_DIR:-$RUNDIR}"
export PULSE_SERVER="\${PULSE_SERVER:-unix:$RUNDIR/pulse/native}"
export PULSE_COOKIE=/dev/null
export XDG_SESSION_TYPE=x11
if [ "\$(id -u)" -eq 0 ] && id "$SH_USER" >/dev/null 2>&1; then
  if command -v runuser >/dev/null 2>&1; then
    exec runuser -u "$SH_USER" -- env \
      HOME="$SH_HOME" DISPLAY="\$DISPLAY" XDG_RUNTIME_DIR="\$XDG_RUNTIME_DIR" \
      PULSE_SERVER="\$PULSE_SERVER" PULSE_COOKIE=/dev/null XDG_SESSION_TYPE=x11 \
      "\$0" "\$@"
  fi
  exec su -s /bin/bash "$SH_USER" -c "\$(printf '%q ' "\$0" "\$@")"
fi
exec $cmd "\$@"
EOF
  chmod 0755 "$LAUNCHER_DIR/streamhost-app-$name"
}

register_sunshine_app() {
  local name="$1" cmd="$2"
  mkdir -p "$SUNSHINE_CFG"
  if [ ! -f "$SUNSHINE_CFG/apps.json" ]; then
    cat > "$SUNSHINE_CFG/apps.json" <<'EOF'
{
  "env": { "PATH": "$(PATH):$(HOME)/.local/bin" },
  "apps": []
}
EOF
  fi
  local changed=0
  if SUNSHINE_APPS="$SUNSHINE_CFG/apps.json" APP_NAME="$name" APP_CMD="$cmd" python3 - <<'PY'
import json, os, sys
p = os.environ["SUNSHINE_APPS"]
try:
    with open(p, encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {"env": {}, "apps": []}
if not isinstance(data, dict):
    data = {"env": {}, "apps": []}
apps = data.setdefault("apps", [])
prep = [
    {"do": "/usr/local/bin/stream-mode.sh", "undo": "/usr/local/bin/stream-mode.sh --reset"}
]
entry = {
    "name": os.environ["APP_NAME"],
    "cmd": os.environ["APP_CMD"],
    "image-path": "desktop.png",
    "prep-cmd": prep,
}
changed = False
for app in apps:
    if app.get("name") == entry["name"]:
        if app.get("cmd") != entry["cmd"]:
            app["cmd"] = entry["cmd"]
            changed = True
        if not app.get("prep-cmd"):
            app["prep-cmd"] = prep
            changed = True
        break
else:
    apps.append(entry)
    changed = True
if changed:
    with open(p, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
sys.exit(0 if changed else 10)
PY
  then
    changed=1
  else
    local rc=$?
    [ "$rc" -eq 10 ] || log "uwaga: nie udało się zaktualizować $SUNSHINE_CFG/apps.json"
  fi
  fix_owner "$SUNSHINE_CFG/apps.json"
  if [ "$changed" -eq 1 ]; then
    log "dopisano aplikację \"$name\" do Sunshine (apps.json)"
  fi
}

reload_sunshine() {
  if pgrep -x sunshine >/dev/null 2>&1; then
    log "restartuję Sunshine, żeby wczytał zmiany w apps.json"
    pkill -x sunshine 2>/dev/null || true
    sleep 1
    if [ -x "$START_SCRIPT" ]; then
      # Zamknij deskryptor blokady (fd 9) w procesie potomnym — inaczej
      # długo żyjące Xvfb/Sunshine dziedziczą flock i kolejna instalacja czeka.
      "$START_SCRIPT" 9>&- >/dev/null 2>&1 || true
    fi
  fi
}

# ---------------------------------------------------------------------------
# Steam
# ---------------------------------------------------------------------------
install_steam() {
  log "Steam: przygotowuję repozytoria (i386 + multiverse)"
  have dpkg || die "brak dpkg"
  dpkg --add-architecture i386 || true
  ensure_multiverse
  apt_prepare

  log "Steam: instaluję biblioteki systemowe (X11/GL/Vulkan/audio)"
  apt-get install -y -qq --no-install-recommends \
    ca-certificates curl xz-utils file \
    xdg-user-dirs zenity xterm dbus-x11 \
    libgl1 libgl1-mesa-dri libglx-mesa0 libegl1 libgbm1 \
    libvulkan1 mesa-vulkan-drivers \
    libnss3 libxss1 libxtst6 libgtk-3-0 libasound2t64 \
    libxrandr2 libxi6 libxcursor1 libxext6 libxfixes3 libxrender1 libsm6 libice6

  local deb="/tmp/streamhost-steam-$$.deb"
  log "Steam: pobieram oficjalny pakiet Valve ($STEAM_DEB_URL)"
  curl -fsSL --retry 3 --max-time 900 -o "$deb" "$STEAM_DEB_URL" \
    || die "nie udało się pobrać pakietu Steam"

  log "Steam: instaluję pakiet (może potrwać kilka minut — pobiera zależności)"
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$deb"; then
    rm -f "$deb"
    die "instalacja pakietu Steam nie powiodła się"
  fi
  rm -f "$deb"

  if ! have steam && [ -x /usr/games/steam ]; then
    ln -sf /usr/games/steam /usr/local/bin/steam
  fi
  have steam || [ -x /usr/games/steam ] || die "brak binarki steam po instalacji"

  write_launcher steam "steam -no-cef-sandbox"
  mkdir -p "$SH_HOME/Desktop" "$SH_HOME/.local/share"
  fix_owner "$SH_HOME/Desktop" "$SH_HOME/.local"
  if have xdg-user-dirs-update; then
    as_streamhost xdg-user-dirs-update >/dev/null 2>&1 || true
  fi

  register_sunshine_app "Steam Big Picture" "$LAUNCHER_DIR/streamhost-app-steam steam://open/bigpicture"
  reload_sunshine
  log "Steam: gotowe — wpis \"Steam Big Picture\" jest w Moonlight"
}

# ---------------------------------------------------------------------------
# Prism Launcher
# ---------------------------------------------------------------------------
prism_release_info() {
  local arch="$1"
  PRISM_FALLBACK_VERSION="$PRISM_FALLBACK_VERSION" python3 - "$arch" <<'PY'
import json, os, re, sys, urllib.request

arch = sys.argv[1]
fallback_version = os.environ.get("PRISM_FALLBACK_VERSION", "12.0.0")
is_arm = arch in ("aarch64", "arm64")
asset_re = re.compile(
    r"PrismLauncher-Linux-(?:aarch64-)?Qt6-Portable-\d+(?:\.\d+)+\.tar\.gz$"
)
url = "https://api.github.com/repos/PrismLauncher/PrismLauncher/releases/latest"
token_file = os.environ.get("GH_TOKEN_FILE", "")
token = ""
if token_file and os.path.exists(token_file):
    try:
        token = open(token_file).read().strip()
    except OSError:
        token = ""

def choose(api_url):
    req = urllib.request.Request(
        api_url,
        headers={"Accept": "application/vnd.github+json", "User-Agent": "streamhost-apps"},
    )
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=25) as response:
        data = json.load(response)
    names = [a.get("name", "") for a in data.get("assets", [])]
    for name in names:
        if not asset_re.match(name):
            continue
        if is_arm != ("aarch64" in name):
            continue
        asset = next(a for a in data["assets"] if a.get("name") == name)
        return data.get("tag_name", "?"), asset["browser_download_url"], name
    raise RuntimeError("brak assetu Portable w release")

try:
    tag, url_dl, name = choose(url)
except Exception:
    tag = fallback_version
    name = (
        f"PrismLauncher-Linux-{'aarch64-' if is_arm else ''}Qt6-Portable-{fallback_version}.tar.gz"
    )
    url_dl = (
        "https://github.com/PrismLauncher/PrismLauncher/releases/download/"
        f"{tag}/{name}"
    )
print(f"{tag}|{url_dl}|{name}")
PY
}

install_prism() {
  log "Prism Launcher: instaluję zależności (Java 21 + Qt/X11/GL)"
  apt_prepare
  apt-get install -y -qq --no-install-recommends \
    ca-certificates curl tar xz-utils \
    openjdk-21-jre \
    libgl1 libgl1-mesa-dri libglx-mesa0 libegl1 libgbm1 \
    libvulkan1 mesa-vulkan-drivers \
    libx11-6 libx11-xcb1 libxcb1 libxcb-cursor0 libxcb-icccm4 libxcb-image0 \
    libxcb-keysyms1 libxcb-randr0 libxcb-render-util0 libxcb-shape0 \
    libxcb-xinerama0 libxcb-xkb1 libxkbcommon0 libxkbcommon-x11-0 \
    libfontconfig1 libfreetype6 libdbus-1-3 libnss3 libasound2t64 \
    libxrandr2 libxi6 libxcursor1 libxext6 libxfixes3 libxrender1 \
    libsm6 libice6 libgtk-3-0 xdg-utils

  local info tag url name
  info="$(prism_release_info "$(uname -m)")" \
    || die "nie udało się ustalić wydania Prism Launcher"
  IFS='|' read -r tag url name <<< "$info"
  log "Prism Launcher: pobieram $tag ($name)"

  local tarball="/tmp/streamhost-prism-$$.tar.gz"
  curl -fsSL --retry 3 --max-time 900 -o "$tarball" "$url" \
    || die "nie udało się pobrać Prism Launcher"

  local tmpdir="/tmp/streamhost-prism-$$"
  rm -rf "$tmpdir"
  mkdir -p "$tmpdir"
  if ! tar -xzf "$tarball" -C "$tmpdir"; then
    rm -rf "$tmpdir" "$tarball"
    die "nie udało się rozpakować archiwum Prism Launcher"
  fi
  rm -f "$tarball"

  [ -f "$tmpdir/PrismLauncher" ] || {
    rm -rf "$tmpdir"
    die "archiwum Prism Launcher nie zawiera pliku PrismLauncher"
  }

  # Nie przenoś danych do katalogu systemowego: bez portable.txt Prism trzyma
  # instancje i konfigurację w katalogach XDG użytkownika streamhost.
  rm -f "$tmpdir/portable.txt"

  rm -rf "$PRISM_DIR"
  mkdir -p "$(dirname "$PRISM_DIR")"
  mv "$tmpdir" "$PRISM_DIR"
  chmod 0755 "$PRISM_DIR/PrismLauncher" "$PRISM_DIR/bin/prismlauncher" 2>/dev/null || true
  fix_owner "$PRISM_DIR"

  write_launcher prism "$PRISM_DIR/PrismLauncher"
  mkdir -p "$SH_HOME/Desktop" "$SH_HOME/.local/share"
  fix_owner "$SH_HOME/Desktop" "$SH_HOME/.local"
  if have xdg-user-dirs-update; then
    as_streamhost xdg-user-dirs-update >/dev/null 2>&1 || true
  fi

  register_sunshine_app "Prism Launcher" "$LAUNCHER_DIR/streamhost-app-prism"
  reload_sunshine
  log "Prism Launcher: gotowe ($tag) — wpis \"Prism Launcher\" jest w Moonlight"
}

# ---------------------------------------------------------------------------
# Status / rejestracja
# ---------------------------------------------------------------------------
app_status() {
  local app="$1"
  case "$app" in
    steam)
      if have steam || [ -x /usr/games/steam ] || [ -x "$LAUNCHER_DIR/streamhost-app-steam" ]; then
        echo "installed"; return 0
      fi
      echo "not-installed"; return 1 ;;
    prism)
      if [ -x "$PRISM_DIR/PrismLauncher" ]; then
        echo "installed"; return 0
      fi
      echo "not-installed"; return 1 ;;
    *) die "nieznana aplikacja: $app (dozwolone: steam, prism)" ;;
  esac
}

register_all() {
  register_sunshine_app "Steam Big Picture" "$LAUNCHER_DIR/streamhost-app-steam steam://open/bigpicture"
  register_sunshine_app "Prism Launcher" "$LAUNCHER_DIR/streamhost-app-prism"
}

# Odtwarza launchery i wpisy Sunshine dla aplikacji, które już są zainstalowane
# (np. po restarcie kontenera z wolumenem /home/streamhost dla Prism Launcher).
ensure_installed() {
  local changed=0
  if have steam || [ -x /usr/games/steam ]; then
    if [ ! -x "$LAUNCHER_DIR/streamhost-app-steam" ]; then
      log "odtwarzam launcher Steam"
      write_launcher steam "steam -no-cef-sandbox"
      changed=1
    fi
    register_sunshine_app "Steam Big Picture" "$LAUNCHER_DIR/streamhost-app-steam steam://open/bigpicture"
  fi
  if [ -x "$PRISM_DIR/PrismLauncher" ]; then
    if [ ! -x "$LAUNCHER_DIR/streamhost-app-prism" ]; then
      log "odtwarzam launcher Prism Launcher"
      write_launcher prism "$PRISM_DIR/PrismLauncher"
      changed=1
    fi
    register_sunshine_app "Prism Launcher" "$LAUNCHER_DIR/streamhost-app-prism"
  fi
  [ "$changed" -eq 1 ] || true
}

usage() {
  cat <<'EOF'
Użycie: streamhost-apps.sh <status|install|register|ensure> [steam|prism]
  status <app>   sprawdź, czy aplikacja jest zainstalowana
  install <app>  zainstaluj aplikację i dodaj wpis do Sunshine
  register       dopisz wpisy Steam/Prism do apps.json
  ensure         odtwórz launchery i wpisy dla już zainstalowanych aplikacji
EOF
}

case "${1:-}" in
  status)
    app_status "${2:-}" ;;
  install)
    app="${2:-}"
    [ -n "$app" ] || { usage >&2; exit 1; }
    lock_install
    case "$app" in
      steam) install_steam ;;
      prism) install_prism ;;
      *) die "nieznana aplikacja: $app (dozwolone: steam, prism)" ;;
    esac ;;
  register)
    lock_install
    register_all ;;
  ensure)
    ensure_installed ;;
  -h|--help|"")
    usage ;;
  *)
    usage >&2; exit 1 ;;
esac
