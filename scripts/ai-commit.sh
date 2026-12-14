#!/usr/bin/env bash
# =============================================================================
#  ai-commit.sh — commit z dynamiczną tożsamością modelu AI
# =============================================================================
#  Autor  = model, który commit wykonuje (auto-detekcja z sesji OpenCode).
#  Współautorzy = wszystkie inne modele, które kiedykolwiek commitowały w repo
#                 (lista w .ai-agents, dopisywana automatycznie).
#
#  Użycie:
#    scripts/ai-commit.sh -m "feat: obsługa bare metalu"
#    scripts/ai-commit.sh -m "fix: pin Sunshine" -m "Szczegóły akapitem."
#
#  Wszystkie argumenty poza -m/-F trafiają wprost do `git commit`
#  (np. --amend, --no-verify).
# =============================================================================
set -Eeuo pipefail
cd "$(dirname "$0")/.."
ROSTER=".ai-agents"

[ $# -gt 0 ] || { echo "użycie: $0 -m \"wiadomość\"" >&2; exit 1; }

scripts/ai-identity.sh --ensure-roster >/dev/null
NAME="$(scripts/ai-identity.sh --name)"
EMAIL="$(scripts/ai-identity.sh --email)"
TRAILER="$(scripts/ai-identity.sh --trailer)"

# --- bezpieczeństwo: nie wpuszczaj sekretów do historii ----------------------
staged="$(git diff --cached --name-only)"
if [ -n "$staged" ] && printf '%s\n' "$staged" | grep -Eq '(^|/)(github_token|\.env(\..*)?|id_[a-z]+|[^/]*\.(pem|key|p12))$'; then
  echo "ODMOWA: w indeksie są pliki, które mogą zawierać sekrety:" >&2
  printf '%s\n' "$staged" | grep -E '(^|/)(github_token|\.env(\..*)?|id_[a-z]+|[^/]*\.(pem|key|p12))$' | sed 's/^/  /' >&2
  echo "Usuń je z indeksu: git restore --staged <plik>" >&2
  exit 1
fi

# roster jest częścią commita — to on pamięta współautorów między sesjami
git add "$ROSTER"

GIT_AUTHOR_NAME="$NAME"   GIT_AUTHOR_EMAIL="$EMAIL" \
GIT_COMMITTER_NAME="$NAME" GIT_COMMITTER_EMAIL="$EMAIL" \
  git commit "$@" -m "$TRAILER"

echo
echo "autor   : $NAME <$EMAIL>"
echo "współaut.: $(scripts/ai-identity.sh --trailer | sed -n 's/^Co-authored-by: //p' | paste -sd ', ' - || true)"
git log -1 --format='commit  : %h %s'
