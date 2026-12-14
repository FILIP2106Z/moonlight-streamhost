#!/usr/bin/env bash
# =============================================================================
#  install.sh — jednolinijkowy instalator moonlight-streamhost
# =============================================================================
#  Użycie:
#    curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash
#
#    # z opcjami bootstrap.sh:
#    curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto --fps 120
#
#  UWAGA: przy `curl | bash` stdin to sam skrypt, dlatego pytania do
#  użytkownika czytamy z /dev/tty (osobny fd 3), a nie ze stdin.
#
#  Co robi:
#    1. Pobiera bootstrap.sh i skrypty pomocnicze z repozytorium
#    2. Pyta o zgodę na uruchomienie OpenCode (agent AI do pomocy)
#    3. Opcjonalnie konfiguruje token GitHub do automatycznego zgłaszania błędów
#    4. Uruchamia właściwą instalację z przekazanych opcji
#
#  Opcje własne install.sh:
#    --no-opencode-prompt    nie pytaj o OpenCode, zainstaluj bez agenta
#    --opencode-prompt       wymuś pytanie o OpenCode (domyślnie tak, gdy TTY)
#    --github-token PLIK     ścieżka do pliku z tokenem GitHub (do issue)
#    Pozostałe argumenty trafiają wprost do bootstrap.sh
# =============================================================================
set -Eeuo pipefail

REPO_URL="https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main"
REPO_API="https://github.com/FILIP2106Z/moonlight-streamhost"
WORK_DIR="$(mktemp -d)"
BOOTSTRAP_ARGS=()
OPENCODE_PROMPT=auto  # auto|yes|no
GH_TOKEN_FILE="${GH_TOKEN_FILE:-}"
SETUP_ISSUES=0

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

log()  { printf '\033[1;36m[install]\033[0m %s\n' "$*"; }
info() { printf '          %s\n' "$*"; }
warn() { printf '\033[1;33m[UWAGA]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[BŁĄD]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
install.sh — jednolinijkowy instalator moonlight-streamhost

Użycie:
  curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash
  curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto --fps 120

  Bez uprawnień roota skrypt zatrzyma się z wyjaśnieniem — instalacja
  pakietów i sterownika wymaga roota (sudo).

Opcje install.sh:
  --no-opencode-prompt    nie pytaj o OpenCode (zainstaluj bez agenta)
  --opencode-prompt       wymuś pytanie o OpenCode
  --github-token PLIK     plik z tokenem GitHub (do zgłaszania błędów)
  --setup-issues          skonfiguruj automatyczne zgłaszanie błędów na GitHub

Wszystkie pozostałe opcje są przekazywane do bootstrap.sh:
  --desktop auto|hyprland|sway|none
  --fps LICZBA            docelowe FPS (24-480)
  --resolution WxH        rozdzielczość startowa
  --hdr                   żądaj HDR (warunkowo)
  --with-xonotic          + gra testowa Xonotic
  --with-benchmarks       + GravityMark
  --no-opencode           bez agenta AI
  --skip-driver           nie ruszaj sterownika GPU
  --check                 tylko pokaż plan

Środowiskowe:
  TS_AUTHKEY=tskey-auth-...   klucz Tailscale (bez przeglądarki)
EOF
}

# --- parsowanie argumentów ----------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --no-opencode-prompt) OPENCODE_PROMPT=no; shift ;;
    --opencode-prompt)    OPENCODE_PROMPT=yes; shift ;;
    --github-token)       GH_TOKEN_FILE="${2:-}"; shift 2 ;;
    --github-token=*)     GH_TOKEN_FILE="${1#*=}"; shift ;;
    --setup-issues)       SETUP_ISSUES=1; shift ;;
    -h|--help)            usage; exit 0 ;;
    *)                    BOOTSTRAP_ARGS+=("$1"); shift ;;
  esac
done

# --- wykrywanie TTY ------------------------------------------------------------
# Przy `curl ... | sudo bash` stdin niesie skrypt, więc pytania czytamy
# z /dev/tty (fd 3). Bez TTY (CI, pipe bez terminala) nie pytamy wcale.
HAS_TTY=0
if { exec 3</dev/tty; } 2>/dev/null; then HAS_TTY=1; fi

ask_tty() {  # ask_tty "Pytanie? " -> zmienna ANS
  ANS=""
  [ "$HAS_TTY" -eq 1 ] || return 0
  IFS= read -r -p "$1" ANS <&3 || ANS=""
}

log "moonlight-streamhost — instalator jednolinijkowy"
info "Repozytorium: $REPO_API"
info "Katalog roboczy: $WORK_DIR"
echo

[ "$(id -u)" -eq 0 ] || die "brak uprawnień roota. Uruchom ponownie przez sudo, np.:
  curl -fsSL $REPO_URL/install.sh | sudo bash
  (albo pobierz install.sh i uruchom: sudo bash install.sh)"

# --- 1. Pobieranie plików -----------------------------------------------------
log "Pobieram skrypty z repozytorium..."

download() {
  local src="$1" dest="$2"
  if ! curl -fsSL --retry 2 --max-time 60 -o "$dest" "$REPO_URL/$src"; then
    die "nie udało się pobrać $src (sieć?)"
  fi
  info "  pobrano: $src"
}

cd "$WORK_DIR"
download "bootstrap.sh" "bootstrap.sh"
mkdir -p scripts
for f in streamhost-session stream-mode.sh theme-material.py ai-issue.sh ai-identity.sh ai-commit.sh verify.sh pair-client.sh lint.sh; do
  download "scripts/$f" "scripts/$f" || warn "brak $f (opcjonalny)"
done
chmod +x bootstrap.sh scripts/* 2>/dev/null || true

# --- 2. Pytanie o OpenCode ----------------------------------------------------
WITH_OPENCODE=1
if [ "$OPENCODE_PROMPT" = no ]; then
  WITH_OPENCODE=0
  info "OpenCode: pomijam (flaga --no-opencode-prompt)"
elif [ "$OPENCODE_PROMPT" = yes ] || { [ "$OPENCODE_PROMPT" = auto ] && [ "$HAS_TTY" -eq 1 ]; }; then
  echo
  log "Agent AI (OpenCode) — pomoc przy problemach"
  cat <<'EOF'

  OpenCode to agent AI, który może pomóc w sytuacjach wymagających
  interwencji człowieka: diagnozować błędy, sprawdzać logi i proponować
  poprawki. Po instalacji uruchomisz go komendą `opencode`.

  Czy zainstalować OpenCode i skonfigurować go do pomocy?
  (możesz odmówić — instalacja streamingu zadziała bez niego)

EOF
  ask_tty "  Zainstalować OpenCode? [T/n] "
  case "$ANS" in
    n|N|nie|Nie|NIE|no|No|NO) WITH_OPENCODE=0; info "OpenCode: pomijam" ;;
    *) WITH_OPENCODE=1; info "OpenCode: instaluję" ;;
  esac
else
  info "OpenCode: instaluję domyślnie (brak TTY — użyj --no-opencode-prompt, aby pominąć)"
fi

if [ "$WITH_OPENCODE" -eq 0 ]; then
  BOOTSTRAP_ARGS+=("--no-opencode")
fi

# --- 3. Konfiguracja GitHub (opcjonalnie, do zgłaszania błędów) ----------------
SETUP_GITHUB=0
if [ "$SETUP_ISSUES" -eq 1 ]; then
  SETUP_GITHUB=1
elif [ "$WITH_OPENCODE" -eq 1 ] && [ "$HAS_TTY" -eq 1 ] && [ "$OPENCODE_PROMPT" != no ]; then
  echo
  log "Automatyczne zgłaszanie błędów na GitHub"
  cat <<'EOF'

  Gdy wystąpi błąd instalacji lub działania, OpenCode może automatycznie
  utworzyć issue na GitHub z logami i diagnostyką. Wymaga to tokenu
  GitHub z uprawnieniem `repo` dla tego repozytorium.

  Token przechowujemy poza repozytorium (domyślnie:
  /root/.config/streamhost/github_token, uprawnienia 600).

EOF
  ask_tty "  Skonfigurować zgłaszanie błędów na GitHub? [t/N] "
  case "$ANS" in
    t|T|tak|Tak|TAK|y|Y) SETUP_GITHUB=1 ;;
    *) info "GitHub: pomijam (błędy zgłosisz ręcznie)" ;;
  esac
fi

if [ "$SETUP_GITHUB" -eq 1 ]; then
  TOKEN_DEST="${GH_TOKEN_FILE:-/root/.config/streamhost/github_token}"
  if [ -n "$GH_TOKEN_FILE" ]; then
    info "GitHub: używam tokenu z $GH_TOKEN_FILE"
  elif [ -r "$TOKEN_DEST" ]; then
    info "GitHub: token już istnieje ($TOKEN_DEST)"
  else
    echo
    cat <<'EOF'
  Jak uzyskać token (device flow, bez wklejania sekretu do czatu):
    1. Otwórz https://github.com/login/device
    2. Podaj kod urządzenia, który pokaże skrypt (github_token — patrz AGENTS.md)
    3. Zatwierdź dostęp dla repozytorium moonlight-streamhost

  Alternatywa: Personal Access Token (fine-grained, Contents: read/write
  tylko dla tego repo) z https://github.com/settings/tokens

EOF
    ask_tty "  Ścieżka do pliku z tokenem (Enter = /root/.config/streamhost/github_token): "
    if [ -n "$ANS" ]; then
      TOKEN_DEST="$ANS"
    fi
    if [ -r "$TOKEN_DEST" ]; then
      info "GitHub: znaleziono token w $TOKEN_DEST"
    else
      warn "Nie znaleziono tokenu w $TOKEN_DEST"
      warn "Po instalacji zapisz go ręcznie (patrz AGENTS.md) —"
      warn "skrypt ai-issue.sh będzie go szukał w tej ścieżce."
      mkdir -p "$(dirname "$TOKEN_DEST")" 2>/dev/null || true
    fi
  fi
  export GH_TOKEN_FILE="$TOKEN_DEST"
fi

# --- 4. Uruchomienie bootstrap.sh ---------------------------------------------
echo
log "Uruchamiam instalację streamingu..."
if [ ${#BOOTSTRAP_ARGS[@]} -gt 0 ]; then
  info "Argumenty: ${BOOTSTRAP_ARGS[*]}"
else
  info "Argumenty: (brak — domyślne)"
fi
info "Katalog: $WORK_DIR"
echo

# Przekaż token do bootstrap (użyje go do pobrania Sunshine przy limitach API)
if [ -n "${GH_TOKEN_FILE:-}" ]; then
  export GH_TOKEN_FILE
fi

# Uruchom bootstrap z tego katalogu (musi widzieć scripts/)
[ "$HAS_TTY" -eq 1 ] && exec 3<&- || true
exec bash "$WORK_DIR/bootstrap.sh" "${BOOTSTRAP_ARGS[@]}"
