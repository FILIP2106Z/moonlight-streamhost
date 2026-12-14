#!/usr/bin/env bash
# Instaluje GravityMark (Tellusim) — natywny benchmark Vulkan z ray tracingiem.
# Licencja: darmowa do użytku prywatnego (EULA w archiwum, potwierdzana przy instalacji).
# Użycie: sudo ./install-gravitymark.sh [wersja]   (domyślnie 1.89)
set -euo pipefail

VER="${1:-1.89}"
DEST=/opt/gravitymark
URL="https://tellusim.com/download/GravityMark_${VER}.run"

[ -x "$DEST/bin/GravityMark.x64" ] && { echo "już zainstalowany: $DEST"; exit 0; }

echo "pobieram $URL (~190 MB)"
curl -sSL --max-time 900 -o /tmp/gravitymark.run "$URL"
mkdir -p "$DEST"
# instalator pyta o akceptację EULA — podajemy 'y' (stdin musiałby inaczej zapętlić licencję)
printf 'y\ny\n' | sh /tmp/gravitymark.run --target "$DEST" --nox11 --noexec >/tmp/gravitymark-install.log 2>&1
rm -f /tmp/gravitymark.run
chmod +x "$DEST"/run_*.sh "$DEST"/bin/* 2>/dev/null || true
echo "zainstalowano w $DEST ($(du -sh "$DEST" | cut -f1))"
echo "skrypty: run_fullscreen_vk_rt.sh (RT), run_fullscreen_vk.sh (raster), run_windowed_vk_rt.sh"
