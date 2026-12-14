#!/usr/bin/env bash
# =============================================================================
#  ai-issue.sh — automatyczne tworzenie issue na GitHub z logów błędów
# =============================================================================
#  Użycie:
#    scripts/ai-issue.sh --title "Błąd instalacji na Ubuntu 24.04" \
#                        --body-file /tmp/error.log \
#                        --label bug
#
#    scripts/ai-issue.sh --title "Problem z myszą" \
#                        --body "Opis problemu..." \
#                        --log /var/log/streamhost-bootstrap.log
#
#  Wymaga:
#    - gh CLI (https://cli.github.com) LUB token GitHub w
#      /root/.config/streamhost/github_token
#    - repozytorium określone przez --repo albo wykrywane z git remote
#
#  Token: jeśli gh nie jest zalogowane, skrypt użyje tokenu z pliku
#  (ścieżka: $GH_TOKEN_FILE albo /root/.config/streamhost/github_token).
# =============================================================================
set -Eeuo pipefail

REPO="${GH_REPO:-FILIP2106Z/moonlight-streamhost}"
TITLE=""
BODY=""
BODY_FILE=""
LOG_FILES=()
LABELS=()
ASSIGNEE=""
TOKEN_FILE="${GH_TOKEN_FILE:-/root/.config/streamhost/github_token}"

usage() {
  sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --title)      TITLE="${2:-}"; shift 2 ;;
    --title=*)    TITLE="${1#*=}"; shift ;;
    --body)       BODY="${2:-}"; shift 2 ;;
    --body=*)     BODY="${1#*=}"; shift ;;
    --body-file)  BODY_FILE="${2:-}"; shift 2 ;;
    --body-file=*) BODY_FILE="${1#*=}"; shift ;;
    --log)        LOG_FILES+=("${2:-}"); shift 2 ;;
    --log=*)      LOG_FILES+=("${1#*=}"); shift ;;
    --label)      LABELS+=("${2:-}"); shift 2 ;;
    --label=*)    LABELS+=("${1#*=}"); shift ;;
    --repo)       REPO="${2:-}"; shift 2 ;;
    --repo=*)     REPO="${1#*=}"; shift ;;
    --assignee)   ASSIGNEE="${2:-}"; shift 2 ;;
    --assignee=*) ASSIGNEE="${1#*=}"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "Nieznany argument: $1 (użyj --help)" >&2; exit 2 ;;
  esac
done

[ -n "$TITLE" ] || { echo "BŁĄD: wymagany --title" >&2; usage >&2; exit 1; }

# --- zbieranie treści ---------------------------------------------------------
TMP_BODY="$(mktemp)"
trap 'rm -f "$TMP_BODY"' EXIT

{
  if [ -n "$BODY" ]; then
    printf '%s\n\n' "$BODY"
  fi
  if [ -n "$BODY_FILE" ] && [ -r "$BODY_FILE" ]; then
    cat "$BODY_FILE"
    printf '\n\n'
  fi

  # Informacje o środowisku (pomocne przy diagnostyce)
  cat <<EOF
---
**Środowisko:**
- Data: $(date -u '+%Y-%m-%d %H:%M UTC')
- Host: $(hostname 2>/dev/null || echo '?')
- OS: $(grep -E '^(PRETTY_NAME|VERSION)=' /etc/os-release 2>/dev/null | tr '\n' ' ' || echo '?')

EOF

  # Dołącz logi (ostatnie 200 linii każdego, przycięte)
  for log in "${LOG_FILES[@]}"; do
    if [ -r "$log" ]; then
      printf '**Log: `%s`**\n```\n' "$log"
      tail -n 200 "$log" 2>/dev/null | head -c 8000 || echo "(błąd odczytu logu)"
      printf '\n```\n\n'
    fi
  done

  # Dodatkowe diagnostyki, jeśli dostępne
  if command -v streamhost-verify >/dev/null 2>&1 || [ -x "$(dirname "$0")/verify.sh" ]; then
    printf '**Wynik verify.sh:**\n```\n'
    "$(dirname "$0")/verify.sh" 2>&1 | head -n 100 || echo "(verify niedostępny)"
    printf '```\n'
  fi
} > "$TMP_BODY"

# --- tworzenie issue ----------------------------------------------------------
create_with_gh() {
  local args=(issue create --repo "$REPO" --title "$TITLE" --body-file "$TMP_BODY")
  for l in "${LABELS[@]}"; do
    [ -n "$l" ] && args+=(--label "$l")
  done
  [ -n "$ASSIGNEE" ] && args+=(--assignee "$ASSIGNEE")
  gh "${args[@]}"
}

create_with_api() {
  local token=""
  if [ -r "$TOKEN_FILE" ]; then
    token="$(cat "$TOKEN_FILE")"
  elif [ -n "${GH_TOKEN:-}" ]; then
    token="$GH_TOKEN"
  elif [ -n "${GITHUB_TOKEN:-}" ]; then
    token="$GITHUB_TOKEN"
  else
    echo "BŁĄD: brak tokenu GitHub (sprawdzono: $TOKEN_FILE, GH_TOKEN, GITHUB_TOKEN)" >&2
    echo "      Albo zainstaluj i zaloguj gh: gh auth login" >&2
    return 1
  fi

  local labels_json='[]'
  if [ ${#LABELS[@]} -gt 0 ]; then
    labels_json="$(printf '"%s",' "${LABELS[@]}" | sed 's/,$//')"
    labels_json="[$labels_json]"
  fi

  python3 - "$REPO" "$TITLE" "$TMP_BODY" "$token" "$labels_json" "$ASSIGNEE" <<'PY'
import json, sys, urllib.request

repo, title, body_file, token, labels_json, assignee = sys.argv[1:7]
body = open(body_file).read()
labels = json.loads(labels_json)

payload = {"title": title, "body": body, "labels": labels}
if assignee:
    payload["assignees"] = [assignee]

data = json.dumps(payload).encode()
req = urllib.request.Request(
    f"https://api.github.com/repos/{repo}/issues",
    data=data,
    headers={
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "User-Agent": "streamhost-ai-issue",
    },
    method="POST",
)
try:
    with urllib.request.urlopen(req, timeout=30) as r:
        result = json.load(r)
        print(result["html_url"])
except Exception as e:
    print(f"BŁĄD API: {e}", file=sys.stderr)
    sys.exit(1)
PY
}

# Wybór metody: preferuj gh, jeśli jest i zalogowane
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  echo "Tworzę issue przez gh CLI..." >&2
  create_with_gh
elif [ -r "$TOKEN_FILE" ] || [ -n "${GH_TOKEN:-}" ] || [ -n "${GITHUB_TOKEN:-}" ]; then
  echo "Tworzę issue przez GitHub API..." >&2
  create_with_api
elif command -v gh >/dev/null 2>&1; then
  echo "gh jest zainstalowane, ale nie zalogowane. Próbuję..." >&2
  create_with_gh || {
    echo "gh nie działa — zaloguj się: gh auth login" >&2
    echo "Albo zapisz token do $TOKEN_FILE" >&2
    exit 1
  }
else
  echo "BŁĄD: brak gh CLI i tokenu GitHub" >&2
  echo "Opcje:" >&2
  echo "  1. Zainstaluj gh: https://cli.github.com/manual/installation" >&2
  echo "  2. Albo zapisz token do: $TOKEN_FILE" >&2
  exit 1
fi
