#!/usr/bin/env bash
# =============================================================================
#  ai-identity.sh — tożsamość commitów dla agentów AI (dynamiczna, per model)
# =============================================================================
#  Autor commita = model, który commit wykonuje (wykrywany z sesji OpenCode).
#  Współautorzy  = wszystkie inne modele z listy .ai-agents (historia repo).
#
#  Użycie:
#    scripts/ai-identity.sh --name             # np. "DeepSeek V4.1 Flash"
#    scripts/ai-identity.sh --email            # np. "deepseek-v4.1-flash-free@opencode.local"
#    scripts/ai-identity.sh --pair             # "Nazwa <email>" (jedna linia)
#    scripts/ai-identity.sh --trailer          # blok trailerów do wiadomości commita
#    scripts/ai-identity.sh --roster           # zawartość .ai-agents
#    scripts/ai-identity.sh --ensure-roster    # dopisz bieżący model do .ai-agents
#    scripts/ai-identity.sh --show             # podsumowanie (diagnostyka)
#
#  Nadpisanie (gdy auto-detekcja nie zna modelu):
#    AI_MODEL_NAME="Claude Opus 4.5" AI_MODEL_ID="claude-opus-4-5" scripts/ai-identity.sh --pair
# =============================================================================
set -Eeuo pipefail
cd "$(dirname "$0")/.."
ROSTER=".ai-agents"
DB="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}"

# --- 1. surowy identyfikator modelu (id + provider) --------------------------
raw_model() {
  if [ -n "${AI_MODEL_ID:-}" ]; then
    printf '%s\n' "$AI_MODEL_ID"; return
  fi
  local sid="${OPENCODE_SESSION_ID:-}"
  [ -n "$sid" ] && [ -r "$DB" ] || return 0
  python3 - "$DB" "$sid" <<'PY' 2>/dev/null || true
import json, sqlite3, sys
db, sid = sys.argv[1], sys.argv[2]
try:
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
    row = con.execute("select model from session_v2 where id=?", (sid,)).fetchone()
except Exception:
    sys.exit(0)
if not row or not row[0]:
    sys.exit(0)
m = json.loads(row[0])
print(m.get("id", ""))
PY
}

MODEL_ID="$(raw_model)"
MODEL_ID="${MODEL_ID:-unknown-ai}"

# --- 2. czytelna nazwa: deepseek-v4.1-flash-free -> DeepSeek V4.1 Flash ------
pretty_name() {
  python3 - "$1" <<'PY'
import re, sys
mid = sys.argv[1]
DROP = {"free", "high", "low", "medium", "max", "thinking", "preview", "latest"}
FIX = {
    "deepseek": "DeepSeek", "gpt": "GPT", "glm": "GLM", "qwen": "Qwen",
    "kimi": "Kimi", "grok": "Grok", "llama": "Llama", "mistral": "Mistral",
    "gemini": "Gemini", "claude": "Claude", "opus": "Opus", "sonnet": "Sonnet",
    "haiku": "Haiku", "minimax": "MiniMax", "codex": "Codex", "o3": "o3",
    "o4": "o4", "ai": "AI", "v": "V",
}
toks = [t for t in re.split(r"[-_]+", mid) if t]
words, num = [], []
for t in toks:
    if re.fullmatch(r"\d+(\.\d+)*", t):
        num.append(t); continue
    if num:
        words.append(".".join(num)); num = []
    sz = re.fullmatch(r"(\d+)([bBmMkK])", t)
    if sz:
        words.append(sz.group(1) + sz.group(2).upper()); continue
    low = t.lower()
    if low in DROP:
        continue
    words.append(FIX.get(low, t[:1].upper() + t[1:]))
if num:
    words.append(".".join(num))
print(" ".join(words) or mid)
PY
}

if [ -n "${AI_MODEL_NAME:-}" ]; then
  NAME="$AI_MODEL_NAME"
else
  NAME="$(pretty_name "$MODEL_ID")"
fi
EMAIL="${AI_MODEL_EMAIL:-${MODEL_ID}@opencode.local}"

# --- 3. lista modeli, które kiedykolwiek commitowały -------------------------
ensure_roster() {
  touch "$ROSTER"
  grep -qxF "$NAME <$EMAIL>" "$ROSTER" || printf '%s <%s>\n' "$NAME" "$EMAIL" >> "$ROSTER"
  LC_ALL=C sort -u -o "$ROSTER" "$ROSTER"
}

trailer() {
  ensure_roster
  printf 'AI-Agent: %s (opencode; model %s)\n' "$NAME" "$MODEL_ID"
  # współautorzy: wszystkie inne modele z historii repo
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ "$line" = "$NAME <$EMAIL>" ] && continue
    printf 'Co-authored-by: %s\n' "$line"
  done < "$ROSTER"
  printf 'Repo-Owner: FILIP2106Z\n'
}

case "${1:---show}" in
  --name)          printf '%s\n' "$NAME" ;;
  --email)         printf '%s\n' "$EMAIL" ;;
  --pair)          printf '%s <%s>\n' "$NAME" "$EMAIL" ;;
  --trailer)       trailer ;;
  --roster)        ensure_roster; cat "$ROSTER" ;;
  --ensure-roster) ensure_roster; printf 'roster: %s model(i)\n' "$(wc -l < "$ROSTER")" ;;
  --show)
    ensure_roster
    printf 'model_id : %s\n' "$MODEL_ID"
    printf 'name     : %s\n' "$NAME"
    printf 'email    : %s\n' "$EMAIL"
    printf 'roster   :\n'
    sed 's/^/           /' "$ROSTER"
    printf 'trailer  :\n'
    trailer | sed 's/^/           /'
    ;;
  -h|--help) sed -n '2,25p' "$0" ;;
  *) echo "nieznana opcja: $1 (użyj --help)" >&2; exit 1 ;;
esac
