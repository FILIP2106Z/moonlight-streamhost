# Tryb Docker — „wszystko w środku"

Obraz `moonlight-streamhost` stawia kompletny host streamingu bez ręcznego
bootstrapu: **Sunshine + Tailscale + Xvfb :99 (XTest) + Openbox + PipeWire
(stereo/5.1/7.1) + panel WWW** na porcie `8080`.

Panel w przeglądarce (styl OpenCode: ciemny motyw, monospace, akcent
`#fab283`) prowadzi przez trzy kroki:

1. **Tailscale** — dodanie maszyny do tailnetu (link logowania albo auth key)
   i pokazanie adresu IP, który wpisujesz w Moonlight (`Add PC`).
2. **Moonlight PIN** — sparowanie klienta 4-cyfrowym PIN-em przez lokalne API
   Sunshine (`POST /api/pin`, konto Web UI tworzone automatycznie).
3. **Aplikacje** — instalacja **Steam** (oficjalny pakiet Valve + biblioteki
   32-bit) i **Prism Launcher** (Qt6 Portable + Java 21) jednym kliknięciem.
   Instalatory dopisują wpisy `Steam Big Picture` i `Prism Launcher` do
   `apps.json`, więc pojawiają się w menu Moonlight.

## Szybki start — docker compose (zalecane)

```bash
git clone https://github.com/FILIP2106Z/moonlight-streamhost.git
cd moonlight-streamhost
docker compose up -d --build
```

Panel: <http://localhost:8080>

Na hoście z NVIDIA potrzebny jest **NVIDIA Container Toolkit** (blok
`deploy.resources` jest już w `docker-compose.yml`). Dla AMD/Intel usuń blok
`deploy` — wystarczy `--device /dev/dri`.

## Szybki start — docker run

```bash
docker build -t moonlight-streamhost .

docker run -d --name streamhost --restart unless-stopped \
  --gpus all --device /dev/dri \
  --device /dev/net/tun --cap-add NET_ADMIN \
  -p 8080:8080 \
  -p 47984-47990:47984-47990/tcp -p 47984-47990:47984-47990/udp \
  -p 48010:48010/tcp -p 48010:48010/udp \
  --shm-size=1g \
  -v streamhost-home:/home/streamhost \
  -v streamhost-ts:/var/lib/tailscale \
  -v streamhost-state:/var/lib/streamhost \
  moonlight-streamhost
```

Bez NVIDIA usuń `--gpus all` (zostaje `--device /dev/dri` dla VAAPI/GL).

Po starcie obraz sam:

- tworzy użytkownika `streamhost` i katalogi (także na świeżych wolumenach),
- generuje `~/.config/sunshine/sunshine.conf` (`capture = x11`, wykryty
  enkoder, `apps.json` z Desktop/Terminal/Test Pattern),
- uruchamia Xvfb `:99`, sesyjny D-Bus + PipeWire z sinkami Sunshine, watcher
  SNI, Openbox i Sunshine jako `streamhost`,
- tworzy konto Web UI Sunshine (`admin` + losowe hasło w
  `/home/streamhost/.sunshine_webui_pass`),
- startuje `tailscaled` (jeśli `/dev/net/tun` istnieje),
- gdy ustawiono `TS_AUTHKEY`, łączy Tailscale w tle,
- oddaje główny proces panelowi WWW.

## Zmienne środowiskowe

| Zmienna | Domyślnie | Opis |
|---|---|---|
| `TS_AUTHKEY` | — | Opcjonalny auth key Tailscale — logowanie bez przeglądarki (panel nadal pokaże IP) |
| `TS_HOSTNAME` | `gpu-stream` | Nazwa maszyny w tailnecie (panel pozwala zmienić przed połączeniem) |
| `PANEL_PASSWORD` | — | Włącza HTTP Basic Auth na panelu (użytkownik `PANEL_USER`, domyślnie `admin`) |
| `PANEL_USER` | `admin` | Użytkownik Basic Auth panelu |
| `STREAMHOST_RESOLUTION` | `1920x1080` | Rozdzielczość Xvfb przy starcie (`WxH`) |
| `STREAMHOST_PANEL_PORT` | `8080` | Port panelu w kontenerze |

Zmienne budowania: `SUNSHINE_TAG` (np. `v2026.914.233613`) wymusza wydanie
Sunshine; domyślnie brany jest najnowszy release z pakietem `.deb` dla Ubuntu
24.04 (fallback 22.04).

Wolumeny:

| Wolumen | Punkt montowania | Co przechowuje |
|---|---|---|
| `streamhost-home` | `/home/streamhost` | konfiguracja Sunshine, konto Web UI, dane Steam/Prism Launcher |
| `streamhost-ts` | `/var/lib/tailscale` | tożsamość maszyny w tailnecie (nie loguj ponownie po restarcie) |
| `streamhost-state` | `/var/lib/streamhost` | stan/logi instalatorów aplikacji |

## Wymagania i bezpieczeństwo

- **GPU**: NVIDIA (NVENC, wymaga NVIDIA Container Toolkit i `--gpus all`),
  AMD/Intel (VAAPI/GL, `--device /dev/dri`). Bez GPU strumień może nie
  wystartować (brak enkodera sprzętowego).
- **Tailscale**: `--device /dev/net/tun --cap-add NET_ADMIN`. Bez TUN-u
  `tailscaled` nie wystartuje, a panel pokaże ostrzeżenie (streaming po LAN
  nadal możliwy przez opublikowane porty).
- **Wejście**: w ścieżce Xvfb/X11 Sunshine wstrzykuje mysz i klawiaturę przez
  **XTest** — `/dev/uinput` i `/dev/input` nie są potrzebne.
- **`--shm-size=1g`** (lub więcej): Steam/Chromium i gry korzystają z
  `/dev/shm`.
- **Panel**: domyślnie **bez hasła** i nasłuchuje na `0.0.0.0:8080`. Nie
  wystawiaj portu 8080 na publiczny internet — ustaw `PANEL_PASSWORD`,
  publikuj tylko na `127.0.0.1` (`-p 127.0.0.1:8080:8080`) albo udostępniaj
  przez Tailscale.
- Porty Moonlight: `47984-47990` TCP/UDP oraz `48010` TCP/UDP.

## WSL2

- Docker Desktop musi mieć włączoną integrację z dystrybucją WSL
  (**Settings → Resources → WSL Integration**); w przeciwnym razie
  `docker` w distro zwraca „The command 'docker' could not be found in this
  WSL 2 distro". Alternatywnie uruchom Dockera natywnie w WSL (systemd).
- Sterownik NVIDIA z Windows jest widoczny w WSL2 przez `/usr/lib/wsl/lib`;
  do kontenera GPU trafia przez `--gpus all` (NVIDIA Container Toolkit).
- Tailscale w kontenerze wymaga `/dev/net/tun` w WSL — sprawdź
  `ls -l /dev/net/tun`; jeśli brak, uruchom `sudo modprobe tun` na hoście WSL.

## Rozwiązywanie problemów

```bash
docker logs -f streamhost
docker exec -it streamhost bash
docker exec streamhost /usr/local/bin/streamhost-setup.sh creds    # ponów konto Web UI
docker exec streamhost /usr/local/bin/streamhost-start.sh    # ponów start stosu
docker exec streamhost /usr/local/bin/streamhost-apps.sh status prism
docker exec streamhost /usr/local/bin/streamhost-apps.sh register
```

- **Panel: „brak /dev/net/tun"** — uruchom kontener z
  `--device /dev/net/tun --cap-add NET_ADMIN`.
- **Sunshine offline** — sprawdź `/var/log/sunshine.log`; najczęściej brak
  enkodera/GPU (`--gpus all` lub `/dev/dri`) albo brak `sunshine_state.json`
  (odtworzysz: `docker exec streamhost /usr/local/bin/streamhost-setup.sh creds`).
- **Steam/Prism nie startuje** — zobacz log instalatora w panelu oraz
  `/home/streamhost/apps/...`; launchery (`/usr/local/bin/streamhost-app-*`)
  uruchamiają aplikację jako `streamhost` z `DISPLAY=:99` i
  `PULSE_SERVER=unix:/run/streamhost/pulse/native`.
- **Zniknęły aplikacje po restarcie z nowym wolumenem home** — entrypoint
  woła `streamhost-apps.sh ensure`, które odtwarza launchery i wpisy Sunshine
  dla zainstalowanych pakietów; Prism Launcher instaluje się w
  `/home/streamhost/apps/prismlauncher`, więc jest w wolumenie.
- **Parowanie PIN-em zwraca 401** — hasło Web UI w
  `/home/streamhost/.sunshine_webui_pass` musi zgadzać się z
  `sunshine_state.json`; usuń stan i wywołaj `streamhost-setup.sh creds` po
  restarcie Sunshine.

## Uwaga o teście obrazu

Obraz jest budowany z Ubuntu 24.04 i oficjalnych pakietów Sunshine/Tailscale,
ale pełny test end-to-end (GPU + Tailscale + Moonlight) wymaga hosta z
Dockerem i GPU. Ten sam mechanizm Xvfb + XTest + PipeWire jest zweryfikowany
w `docs/CONTAINER.md` i `docs/FINDINGS-CONTAINER-2026-12.md`.
