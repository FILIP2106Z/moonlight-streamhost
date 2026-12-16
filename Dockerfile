# syntax=docker/dockerfile:1.7
# =============================================================================
#  moonlight-streamhost — obraz Docker "wszystko w środku"
# =============================================================================
#  Obraz zawiera: Sunshine, Tailscale, Xvfb + Openbox, PipeWire (sinki
#  Sunshine stereo/5.1/7.1), panel WWW (port 8080) w stylu OpenCode do:
#    - dodania maszyny w Tailscale (link do logowania lub auth key) i pokazania IP,
#    - sparowania Moonlight 4-cyfrowym PIN-em,
#    - instalacji Steam i Prism Launcher jednym kliknięciem.
#
#  Budowanie:
#    docker build -t moonlight-streamhost .
#  (opcjonalnie: --build-arg SUNSHINE_TAG=v2026.914.233613)
#
#  Uruchomienie (NVIDIA Container Toolkit; AMD/Intel: bez --gpus, wystarczy /dev/dri):
#    docker run -d --name streamhost --gpus all \
#      --device /dev/dri \
#      --device /dev/net/tun --cap-add NET_ADMIN \
#      -p 8080:8080 \
#      -p 47984-47990:47984-47990/tcp -p 47984-47990:47984-47990/udp \
#      -p 48010:48010/tcp -p 48010:48010/udp \
#      --shm-size=1g \
#      -v streamhost-home:/home/streamhost \
#      -v streamhost-ts:/var/lib/tailscale \
#      moonlight-streamhost
#  Panel: http://localhost:8080
# =============================================================================
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG SUNSHINE_TAG=
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    DEBIAN_FRONTEND=noninteractive \
    TZ=Etc/UTC \
    NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=all \
    STREAMHOST_RESOLUTION=1920x1080 \
    STREAMHOST_DISPLAY=:99 \
    STREAMHOST_PANEL_PORT=8080 \
    STREAMHOST_PANEL_LISTEN=0.0.0.0 \
    STREAMHOST_TUNNEL=auto \
    TS_HOSTNAME=gpu-stream

# --- 1. Pakiety systemowe: Xvfb, audio, Python panelu, biblioteki gier ------
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        ca-certificates curl unzip xz-utils file gnupg \
        python3 python3-dbus python3-gi gir1.2-glib-2.0 \
        xvfb x11-utils x11-xserver-utils xauth xterm openbox \
        dbus dbus-x11 \
        pipewire pipewire-pulse wireplumber libspa-0.2-modules pulseaudio-utils \
        ffmpeg \
        pciutils iproute2 iptables procps util-linux \
        fonts-dejavu-core fonts-liberation fontconfig \
        qt6-qpa-plugins \
        libgl1 libgl1-mesa-dri libglx-mesa0 libegl1 libgbm1 \
        libvulkan1 mesa-vulkan-drivers mesa-va-drivers \
        libnss3 libxss1 libxtst6 libgtk-3-0 libasound2t64 \
        xdg-utils xdg-user-dirs zenity \
    && rm -rf /var/lib/apt/lists/*

# --- 2. Sunshine (deb dla Ubuntu 24.04/22.04 z oficjalnego wydania) ---------
COPY --chmod=0755 scripts/docker-install-sunshine.sh /tmp/docker-install-sunshine.sh
RUN SUNSHINE_TAG="${SUNSHINE_TAG}" /tmp/docker-install-sunshine.sh "${SUNSHINE_TAG}" \
    && rm -f /tmp/docker-install-sunshine.sh

# --- 3. Tailscale (repo Ubuntu noble) ----------------------------------------
RUN set -eux; \
    curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg \
      -o /usr/share/keyrings/tailscale-archive-keyring.gpg; \
    curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.tailscale-keyring.list \
      -o /etc/apt/sources.list.d/tailscale.list; \
    apt-get update -qq; \
    apt-get install -y -qq --no-install-recommends tailscale; \
    rm -rf /var/lib/apt/lists/*

# --- 3b. cloudflared (automatyczny tymczasowy URL panelu przed Tailscale) ----
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) cf_arch=amd64 ;; \
      arm64) cf_arch=arm64 ;; \
      *) echo "nieobsługiwana architektura: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${cf_arch}" \
      -o /usr/local/bin/cloudflared; \
    chmod 0755 /usr/local/bin/cloudflared; \
    /usr/local/bin/cloudflared --version

# --- 4. Użytkownik sesji (Xvfb/Sunshine/Steam/Prism działają bez roota) ------
RUN set -eux; \
    useradd -r -m -d /home/streamhost -s /bin/bash streamhost; \
    for g in video render input audio; do \
      getent group "$g" >/dev/null 2>&1 || groupadd "$g"; \
      usermod -aG "$g" streamhost; \
    done; \
    mkdir -p /home/streamhost /run/streamhost /var/lib/streamhost \
             /var/lib/tailscale /run/tailscale /var/log /tmp/.X11-unix; \
    chown streamhost:streamhost /home/streamhost /run/streamhost; \
    chmod 700 /run/streamhost; \
    chmod 1777 /tmp/.X11-unix

# --- 5. Pliki repo, panel i skrypty runtime ----------------------------------
WORKDIR /opt/streamhost
COPY bootstrap.sh install.sh README.md AGENTS.md LICENSE ./
COPY docs/ ./docs/
COPY scripts/ ./scripts/

RUN set -eux; \
    chmod 0755 bootstrap.sh install.sh scripts/*.sh scripts/streamhost-sni.py scripts/streamhost-panel.py scripts/streamhost-panel.html; \
    mkdir -p /opt/streamhost/panel; \
    install -m 0644 scripts/streamhost-panel.html /opt/streamhost/panel/streamhost-panel.html; \
    install -m 0755 scripts/streamhost-panel.py /opt/streamhost/panel/streamhost-panel.py; \
    install -m 0755 scripts/docker-entrypoint.sh /usr/local/bin/streamhost-docker-entrypoint.sh; \
    install -m 0755 scripts/docker-setup.sh /usr/local/bin/streamhost-setup.sh; \
    install -m 0755 scripts/docker-start.sh /usr/local/bin/streamhost-start.sh; \
    install -m 0755 scripts/docker-stop.sh /usr/local/bin/streamhost-stop.sh; \
    install -m 0755 scripts/streamhost-apps.sh /usr/local/bin/streamhost-apps.sh; \
    install -m 0755 scripts/streamhost-audio.sh /usr/local/bin/streamhost-audio.sh; \
    install -m 0755 scripts/streamhost-sni.py /usr/local/bin/streamhost-sni.py; \
    install -m 0755 scripts/stream-mode.sh /usr/local/bin/stream-mode.sh; \
    install -m 0755 scripts/pair-client.sh /usr/local/bin/streamhost-pair-client.sh; \
    ln -sf /opt/streamhost/panel/streamhost-panel.py /usr/local/bin/streamhost-panel; \
    python3 -m py_compile /opt/streamhost/panel/streamhost-panel.py /opt/streamhost/scripts/streamhost-sni.py; \
    find /opt/streamhost -name '__pycache__' -type d -prune -exec rm -rf {} +; \
    rm -rf /tmp/*

EXPOSE 8080/tcp 47984-47990/tcp 47984-47990/udp 48010/tcp 48010/udp

HEALTHCHECK --interval=10s --timeout=3s --start-period=25s --retries=6 \
  CMD curl -fsS "http://127.0.0.1:${STREAMHOST_PANEL_PORT:-8080}/api/health" >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/streamhost-docker-entrypoint.sh"]
CMD ["serve"]
