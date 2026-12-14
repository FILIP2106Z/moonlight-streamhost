#!/usr/bin/env bash
# Szybka diagnostyka hosta streamingu.
set -uo pipefail
sec() { printf '\n=== %s ===\n' "$*"; }

sec "GPU"
nvidia-smi --query-gpu=name,driver_version,memory.used,memory.total --format=csv 2>/dev/null || lspci | grep -Ei 'vga|3d'

sec "Usługi"
systemctl is-active xorg-headless openbox pulseaudio-system sunshine tailscaled 2>&1

sec "X / OpenGL"
DISPLAY=:0 xdpyinfo 2>&1 | grep -E 'dimensions|depth of root'
DISPLAY=:0 glxinfo -B 2>/dev/null | grep -E 'OpenGL renderer|OpenGL version'

sec "Audio"
PULSE_SERVER=unix:/run/pulse/native pactl info 2>&1 | grep -E 'Default Sink|Default Source'

sec "Porty Sunshine"
ss -tlnp 2>/dev/null | grep -E '4798|4799' || echo "brak nasłuchu!"

sec "Tailscale"
tailscale status 2>&1 | head -5
tailscale ip -4 2>&1

sec "Enkoder (log Sunshine)"
grep -E 'Found .* encoder' /root/.config/sunshine/sunshine.log 2>/dev/null | tail -2 || echo "brak logu"

sec "Test NVENC 5 s"
ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=60 -t 5 \
  -c:v h264_nvenc -preset p4 -b:v 20M -y /tmp/verify-nvenc.mp4 2>&1 | tail -2 \
  && echo "NVENC OK ($(du -h /tmp/verify-nvenc.mp4 | cut -f1))" || echo "NVENC FAIL"
