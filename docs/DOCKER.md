# Tryb Docker — „wszystko w środku"

Obraz `moonlight-streamhost` stawia kompletny host streamingu bez ręcznego
bootstrapu: **Sunshine + Tailscale + Xvfb :99 (XTest) + Openbox + PipeWire
(stereo/5.1/7.1) + panel WWW** na porcie `8080`.

Panel w przeglądarce (styl OpenCode: ciemny motyw, monospace, akcent
`#fab283`) prowadzi przez trzy kroki i pokazuje diagnostykę:

1. **Tailscale** — dodanie maszyny do tailnetu (link logowania albo auth key)
   i pokazanie adresu IP, który wpisujesz w Moonlight (`Add PC`).
2. **Moonlight PIN** — sparowanie klienta 4-cyfrowym PIN-em przez lokalne API
   Sunshine: panel pobiera listę oczekujących klientów (`GET /api/pin`) z ich
   nazwą i adresem, pozwala wybrać właściwego lub anulować nieaktualne
   parowanie (`DELETE /api/pin`), a następnie wysyła `POST /api/pin` z
   `pairing_id`, `pin` i `name` (starsze Sunshine bez `GET /api/pin` nadal
   obsługujemy starym `POST {pin, name}`). Panel czeka do 20 s na dokończenie
   handshake'u w Moonlight. Konto Web UI Sunshine jest tworzone automatycznie
   przed startem Sunshine. W panelu jest też rozwijana ściągawka „Jak
   sprawdzić nazwę klienta?” (Windows/Android/iOS/Linux/macOS) i wyjaśnienie
   typowych przyczyn odrzucenia PIN-u.
3. **Aplikacje** — instalacja **Steam** (oficjalny pakiet Valve + biblioteki
   32-bit) i **Prism Launcher** (Qt6 Portable + Java 21) jednym kliknięciem.
   Pasek postępu pokazuje etap i procent, a instalatory dopisują wpisy
   `Steam Big Picture` i `Prism Launcher` do `apps.json`, więc pojawiają się w
   menu Moonlight.
4. **Logi i diagnostyka** — zakładki z podglądem na żywo: **Docker** (mirror
   stdout/stderr kontenera, odpowiednik `docker logs`), **Sunshine**,
   **Tailscale**, **Tunel**, **Steam** i **Prism**, z auto-odświeżaniem i
   kopiowaniem.

### Panel na komputerze klienta jeszcze przed Tailscale

Obraz zawiera `cloudflared` i przy starcie automatycznie uruchamia tymczasowy
**Cloudflare Quick Tunnel** do panelu (bez konta Cloudflare). Adres
`https://<losowy>.trycloudflare.com/?token=<token>` jest pokazany w sekcji
„Panel na komputerze klienta” (można go skopiować jednym przyciskiem) oraz w
`docker logs streamhost`. Dzięki temu na kliencie można otworzyć panel i
skonfigurować parowanie/aplikacje **zanim** zalogujesz Tailscale.

- Tunel wymaga wygenerowanego tokenu (link z `?token=…` ustawia cookie
  `HttpOnly` i przekierowuje bez tokenu w URL; wejście na adres
  `trycloudflare.com` bez tokenu zwraca 403, gdy panel nie ma hasła Basic
  Auth). Token jest trwały w wolumenie `streamhost-state`
  (`/var/lib/streamhost/panel_token`) albo można go ustawić przez
  `STREAMHOST_PANEL_TOKEN`.
- Adres quick tunnel jest losowy i zmienia się po restarcie tunelu/kontenera
  — panel i logi zawsze pokazują aktualny.
- Wyłącz tunel: `STREAMHOST_TUNNEL=0` (albo `off`/`false`). Wtedy panel działa
  tylko lokalnie / w LAN / przez Tailscale.
- Panel pokazuje też listę **adresów awaryjnych**: `http://localhost:8080`
  (ten komputer / host WSL), wykryte IP kontenera/hosta oraz opcjonalny adres
  z `STREAMHOST_PANEL_PUBLIC_URL` (np. `http://192.168.1.20:8080`). Przydają
  się, gdy klient jest w tej samej sieci albo tunel chwilowo nie działa.
- Nie udostępniaj linku z tokenem obcym osobom — daje pełny dostęp do panelu
  (instalacja aplikacji, parowanie).

## Szybki start — docker compose (zalecane)

```bash
git clone https://github.com/FILIP2106Z/moonlight-streamhost.git
cd moonlight-streamhost

# WSL2 (Windows, GPU NVIDIA) — bez NVIDIA Container Toolkit:
docker compose -f docker-compose.yml -f docker-compose.wsl.yml up -d --build

# Linux z NVIDIA Container Toolkit:
docker compose up -d --build
```

Panel: <http://localhost:8080>

Na hoście z NVIDIA na zwykłym Linuxie potrzebny jest **NVIDIA Container
Toolkit** (blok `deploy.resources` jest już w `docker-compose.yml`). Dla
AMD/Intel usuń blok `deploy` — wystarczy `--device /dev/dri`.

**WSL2 z GPU NVIDIA**: użyj nakładki `docker-compose.wsl.yml` (przekazuje
`/dev/dxg`, `/usr/lib/wsl/lib` i `/usr/lib/wsl/drivers`, resetuje
`deploy.resources` — bez NVIDIA Container Toolkit):

```bash
docker compose -f docker-compose.yml -f docker-compose.wsl.yml up -d --build
```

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
| `STREAMHOST_TUNNEL` | `auto` | Automatyczny tymczasowy URL panelu przez Cloudflare Quick Tunnel; `0`/`off` wyłącza |
| `STREAMHOST_PANEL_TOKEN` | losowy | Wymusza własny token dostępu do panelu przez tunel (domyślnie generowany i zapisywany w `/var/lib/streamhost/panel_token`) |
| `STREAMHOST_PANEL_PUBLIC_URL` | — | Dodatkowy adres panelu (np. `http://192.168.1.20:8080`) pokazywany w sekcji adresów awaryjnych; można podać kilka po przecinku |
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
| `streamhost-state` | `/var/lib/streamhost` | stan/logi instalatorów, mirror logów kontenera (`container.log`), token tunelu |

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
- **Panel**: domyślnie **bez hasła** i nasłuchuje na `0.0.0.0:8080`, ale
  dostęp przez automatyczny tunel jest chroniony tokenem z linku
  (`?token=…`). Na potrzeby większego bezpieczeństwa ustaw `PANEL_PASSWORD`
  (Basic Auth; token tunelu nadal działa jako alternatywa) i nie publikuj
  portu 8080 wprost na publiczny internet — publikuj tylko na `127.0.0.1`
  (`-p 127.0.0.1:8080:8080`), w LAN albo przez Tailscale. Tunel wyłączysz
  przez `STREAMHOST_TUNNEL=0`.
- Porty Moonlight: `47984-47990` TCP/UDP oraz `48010` TCP/UDP.

## WSL2

Sterownik GPU z Windows jest widoczny w dystrybucji WSL2 przez `/dev/dxg`,
`/usr/lib/wsl/lib` (libcuda, libnvidia-encode, `nvidia-smi`) oraz sterowniki
`/usr/lib/wsl/drivers` (NVLT). Kontener nie potrzebuje wtedy NVIDIA Container
Toolkit — wystarczy przekazać te urządzenia i katalogi.

Sprawdzone w Arch WSL2 z natywnym Dockerem (systemd):

```bash
# w dystrybucji WSL2 (przykład dla Arch):
sudo pacman -S docker docker-buildx docker-compose
sudo systemctl enable --now docker.service

cd moonlight-streamhost
docker compose -f docker-compose.yml -f docker-compose.wsl.yml up -d --build
```

Nakładka `docker-compose.wsl.yml` dodaje `/dev/dxg`, montuje `/usr/lib/wsl/lib`
i `/usr/lib/wsl/drivers` tylko do czytania, ustawia `LD_LIBRARY_PATH` oraz
resetuje `deploy.resources.devices` (wymaga Docker Compose >= 2.24).
Równoważny `docker run` (zweryfikowany):

```bash
docker build -t moonlight-streamhost .
docker run -d --name streamhost --restart unless-stopped \
  --device /dev/dri --device /dev/dxg \
  --device /dev/net/tun --cap-add NET_ADMIN \
  -v /usr/lib/wsl/lib:/usr/lib/wsl/lib:ro \
  -v /usr/lib/wsl/drivers:/usr/lib/wsl/drivers:ro \
  -p 8080:8080 \
  -p 47984-47990:47984-47990/tcp -p 47984-47990:47984-47990/udp \
  -p 48010:48010/tcp -p 48010:48010/udp \
  --shm-size=1g \
  -v streamhost-home:/home/streamhost \
  -v streamhost-ts:/var/lib/tailscale \
  -v streamhost-state:/var/lib/streamhost \
  moonlight-streamhost
```

Po starcie `streamhost-setup.sh` sam wykrywa `/usr/lib/wsl/lib/nvidia-smi`,
wybiera `encoder = nvenc` i dokłada `/usr/lib/wsl/lib` do `LD_LIBRARY_PATH`
procesów Sunshine. Sprawdzenie:

```bash
docker exec streamhost grep -E 'capture|encoder' /home/streamhost/.config/sunshine/sunshine.conf
# capture = x11
# encoder = nvenc
curl -s http://127.0.0.1:8080/api/status | python3 -m json.tool | head -30
```

- **Docker Desktop**: musi mieć włączoną integrację z dystrybucją WSL
  (**Settings → Resources → WSL Integration**); bez niej `docker` w distro
  zwraca „The command 'docker' could not be found in this WSL 2 distro".
  Zamiast tego można użyć natywnego Dockera w WSL jak wyżej.
- **Brak GPU / `nvidia-smi` w kontenerze**: upewnij się, że przekazano
  `/dev/dxg` oraz oba montowania `/usr/lib/wsl/lib` i `/usr/lib/wsl/drivers`
  (samo `/usr/lib/wsl/lib` nie wystarcza — sterownik NVLT leży w
  `/usr/lib/wsl/drivers/nvlti.inf_*`).
- **Tailscale w kontenerze** wymaga `/dev/net/tun` w WSL — sprawdź
  `ls -l /dev/net/tun`; jeśli brak, uruchom `sudo modprobe tun` na hoście WSL.

## Parowanie PIN-em (API Sunshine ≥ 2026.9)

1. W Moonlight wybierz **Add PC**, wpisz adres IP hosta (panel pokazuje IP
   Tailscale po zalogowaniu) i uruchom parowanie — Moonlight wyświetli
   4-cyfrowy PIN i zostawi otwarte okno parowania (nie zamykaj go).
2. W panelu wybierz właściwego klienta z listy **Oczekujący klient w
   Sunshine** (pokazuje nazwę i adres zgłoszone przez Moonlight), wpisz PIN i
   kliknij **Sparuj** (albo CLI:
   `docker exec streamhost /usr/local/bin/streamhost-pair-client.sh 1234 moj-klient`).
   Nazwa klienta jest brana automatycznie z listy; pole „Nazwa klienta” jest
   opcjonalne (potrzebne tylko w starszym Sunshine).
3. Panel wywołuje `GET /api/pin` (lista `pairings`), wybiera `pairing_id`,
   wysyła `POST /api/pin` z `{pairing_id, pin, name}` i czeka do 20 s na
   dokończenie handshake'u. Sunshine odpowiada `{"status": true}`. Brak
   oczekującego klienta kończy się czytelnym komunikatem „najpierw uruchom
   parowanie w Moonlight”.
4. Nieaktualny wpis (np. po zamknięciu okna Moonlight) możesz usunąć
   przyciskiem **Anuluj** przy kliencie — panel woła `DELETE /api/pin` z
   `pairing_id`. Sesja parowania w Sunshine wygasa po ok. 5 minutach.
5. Starsze Sunshine (brak `GET /api/pin`, HTTP 404/405) dostaje stary
   `POST /api/pin {pin, name}`.

**Jak sprawdzić nazwę klienta** (przydaje się, gdy na liście są 2 urządzenia):
Windows: Ustawienia → System → Informacje → Nazwa urządzenia (lub
`hostname` w PowerShell); Android: Ustawienia → O tym telefonie → Nazwa
urządzenia; iOS/iPadOS: Ustawienia → Ogólne → Informacje → Nazwa;
Linux/macOS: `hostname` w terminalu.

**Dlaczego PIN bywa odrzucany?** Najczęściej okno parowania w Moonlight zostało
zamknięte albo wygasło (5 min), wybrany jest stary/inny klient z listy,
PIN przepisano z nieaktualnego okna albo panel był starszy i timeout 10 s
ścigał się z limitem Sunshine. Aktualny panel czeka 20 s i pokazuje listę
oczekujących; w razie potrzeby anuluj stary wpis i uruchom **Add PC** ponownie.

Gdyby Sunshine zwracał `307 /welcome` lub `401`:

```bash
docker exec streamhost /usr/local/bin/streamhost-setup.sh creds   # odtwórz konto/hasło
docker restart streamhost                                         # wczytaj stan przed startem Sunshine
```

## Rozwiązywanie problemów

```bash
docker logs -f streamhost
docker exec -it streamhost bash
docker exec streamhost /usr/local/bin/streamhost-setup.sh creds    # ponów konto Web UI
docker exec streamhost /usr/local/bin/streamhost-start.sh    # ponów start stosu
docker exec streamhost /usr/local/bin/streamhost-apps.sh status prism
docker exec streamhost /usr/local/bin/streamhost-apps.sh register
```

W panelu sekcja **Logi i diagnostyka** pokazuje te same źródła bez wchodzenia
do kontenera: `GET /api/logs?source=docker|sunshine|tailscale|tunnel|steam|prism&lines=250`
(wymaga uwierzytelnienia panelu). `docker` czyta mirror
`/var/lib/streamhost/container.log` zapisywany przez entrypoint (stdout/stderr
kontenera), `sunshine` czyta `/home/streamhost/.config/sunshine/sunshine.log`,
`tailscale` łączy `/var/log/streamhost-tailscale-up.log` i
`/var/log/tailscaled.log`, a `steam`/`prism` — logi instalatorów.

- **`could not select device driver "nvidia"`** — na WSL2 to brak NVIDIA
  Container Toolkit (nie jest potrzebny): uruchom
  `docker compose -f docker-compose.yml -f docker-compose.wsl.yml up -d --build`.
  Na zwykłym Linuxie doinstaluj NVIDIA Container Toolkit albo usuń blok
  `deploy.resources` z `docker-compose.yml` (AMD/Intel).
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
- **Brak publicznego URL panelu / tunel w błędzie** — sprawdź zakładkę
  **Tunel** w logach panelu; `cloudflared` musi mieć dostęp do internetu
  (port 7844 UDP/TCP). Link z tokenem znajdziesz też w
  `/var/lib/streamhost/panel_token` i `docker logs streamhost`. Możesz ponowić
  tunel przyciskiem **Ponów / odśwież tunel** (`POST /api/tunnel/restart`).
  Tunel wyłączysz przez `STREAMHOST_TUNNEL=0`.

## Uwaga o teście obrazu

Obraz jest budowany z Ubuntu 24.04 i oficjalnych pakietów Sunshine/Tailscale.
Zweryfikowano na WSL2 z GPU NVIDIA (RTX 3050): build obrazu, start Xvfb +
PipeWire + Sunshine z `encoder = nvenc`, panel (także Basic Auth), Tailscale
(`tailscaled` + generowanie linku logowania), parowanie przez API Sunshine
(brak oczekującego klienta / walidacja PIN) oraz instalację Steam i Prism
Launcher 12.0.0 z wpisami w `apps.json` i launcherów w wolumenie. Pełny
strumień do klienta Moonlight (rzeczywiste parowanie PIN-em i obraz z GPU)
wymaga klienta Moonlight w sieci i nie był tu wykonany. Wcześniejszy mechanizm
Xvfb + XTest + PipeWire jest opisany w `docs/CONTAINER.md` i
`docs/FINDINGS-CONTAINER-2026-12.md`.
