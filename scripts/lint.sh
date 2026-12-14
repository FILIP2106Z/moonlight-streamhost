#!/usr/bin/env bash
# Lokalny lint (to samo, co robiłby CI): składnia bash, shellcheck, składnia Pythona.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== bash -n =="
for f in bootstrap.sh install.sh scripts/*.sh scripts/streamhost-session; do
  bash -n "$f"; echo "ok: $f"
done

echo "== shellcheck =="
if command -v shellcheck >/dev/null; then
  shellcheck -S warning bootstrap.sh install.sh scripts/*.sh scripts/streamhost-session && echo "ok: shellcheck"
else
  echo "shellcheck nie zainstalowany (apt install shellcheck) - pomijam"
fi

echo "== py_compile =="
python3 -m py_compile scripts/*.py && echo "ok: python"

echo "== theme-material self-test =="
python3 scripts/theme-material.py --check >/dev/null && echo "ok: palety (WCAG AA)"
