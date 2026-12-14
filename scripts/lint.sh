#!/usr/bin/env bash
# Lokalny lint (to samo, co robiłby CI): składnia bash, shellcheck, składnia Pythona.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== bash -n =="
for f in bootstrap.sh scripts/*.sh; do bash -n "$f"; echo "ok: $f"; done

echo "== shellcheck =="
if command -v shellcheck >/dev/null; then
  shellcheck -S warning bootstrap.sh scripts/*.sh && echo "ok: shellcheck"
else
  echo "shellcheck nie zainstalowany (apt install shellcheck) - pomijam"
fi

echo "== py_compile =="
python3 -m py_compile scripts/measure-rtt.py scripts/vram-fill.py && echo "ok: python"
