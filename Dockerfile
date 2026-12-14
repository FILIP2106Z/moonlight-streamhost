# =============================================================================
#  Obraz kontenera dla moonlight-streamhost
# =============================================================================
#  UWAGA: to szkielet do uruchomienia na hoście z GPU i NVIDIA Container Toolkit.
#  Nie jest przetestowany end-to-end w CI — w kontenerze trzeba podać urządzenia
#  (patrz docs/CONTAINER.md). Bez /dev/uinput nie ma pada, bez /dev/net/tun nie
#  ma Tailscale. Oba są opcjonalne dla samego streamingu obrazu.
#
#  Budowanie:
#    docker build -t moonlight-streamhost .
#
#  Uruchomienie (host z NVIDIA):
#    docker run -d --name streamhost --gpus all \
#      --device /dev/dri --device /dev/uinput --device /dev/input \
#      --device /dev/net/tun \
#      --cap-add NET_ADMIN \
#      -p 47984-47990:47984-47990/tcp -p 47984-47990:47984-47990/udp \
#      -p 48010:48010/tcp -p 48010:48010/udp \
#      moonlight-streamhost
#
#  Wariant Wayland (sway + Material You) w kontenerze:
#    ./bootstrap.sh --desktop auto --skip-driver
#  Bootstrap sam doinstaluje sway/waybar/wofi (Ubuntu 24.04 nie ma Hyprlanda
#  w repo, więc "auto" wybiera sway). Działa bez fizycznego monitora.
# =============================================================================
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    DISPLAY=:0 \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=all

# Pakiety, których bootstrap nie doinstaluje w trybie kontenera (brak systemd),
# plus podstawy X11/audio. ffmpeg bywa potrzebny do self-testu NVENC.
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        ca-certificates curl unzip python3 pciutils \
        xorg xinit x11-utils x11-xserver-utils mesa-utils \
        openbox xterm dbus-x11 \
        pulseaudio pulseaudio-utils \
        ffmpeg \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/streamhost

# Skrypty repo — bootstrap musi leżeć obok scripts/, bo stąd bierze stream-mode.sh
COPY bootstrap.sh install.sh ./
COPY scripts/ ./scripts/
RUN chmod +x bootstrap.sh install.sh scripts/*.sh scripts/*.py scripts/streamhost-session

# Katalogi runtime dla X11 i sesji (bez systemd nie ma tmpfiles)
RUN mkdir -p /tmp/.X11-unix /run/user/0 /var/lib/streamhost /var/log \
    && chmod 1777 /tmp/.X11-unix && chmod 700 /run/user/0

EXPOSE 47984-47990/tcp 47984-47990/udp 48010/tcp 48010/udp

# Domyślnie: pokaż plan (bezpieczne), a dopiero potem setup + start.
# W praktyce: docker run ... bootstrap.sh --skip-driver && streamhost-start.sh
ENTRYPOINT ["/bin/bash"]
CMD ["-lc", "cd /opt/streamhost && ./bootstrap.sh --check"]
