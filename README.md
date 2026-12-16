# moonlight-streamhost

Jednokomendowy bootstrap hosta streamingu gier: **GPU w chmurze → Sunshine → Tailscale → Moonlight**.

Skrypt stawia kompletne, działające środowisko na świeżej maszynie z GPU (VM lub bare metal):
headless Xorg, kodowanie sprzętowe (NVENC / VAAPI), virtualny pad przez `/dev/uinput`,
wirtualne wyjście audio i tunel Tailscale — bez klienta VPN na routerze.

Opcjonalnie (`--desktop`) zamiast Xorga stawia **pulpit Wayland** — Hyprland lub sway —
z motywem **Material You** (paleta z koloru nasiona, tapeta, Waybar, terminal foot).
Domyślna, sprawdzona ścieżka Xorg pozostaje bez zmian.

## Szybki start — jedna linijka

> Pełna instrukcja krok po kroku (po instalacji, parowanie, mysz/klawiatura,
> zgłaszanie błędów): **[docs/INSTALL.md](docs/INSTALL.md)**.

Na maszynie z GPU (Ubuntu/Debian/Fedora/Arch/openSUSE, root/sudo) wklej:

```bash
# Instalator jednolinijkowy — pobiera wszystko, stawia Sunshine + Tailscale
# i pyta, czy doinstalować OpenCode (agent AI do pomocy przy problemach):
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash

# Wariant z pulpitem Wayland (Hyprland/sway, Material You) i 120 fps:
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto --fps 120
```

Co dalej (2 minuty po instalacji ~5–10 min):

1. Jeśli instalator napisał **ZRÓB REBOOT** → `sudo systemctl reboot`.
2. Zaloguj Tailscale (o ile instalacja tego nie zrobiła):
   `tailscale up --accept-dns=false --hostname gpu-stream`, potem
   `tailscale ip -4` — ten adres wpiszesz w Moonlight.
3. W Moonlight: **Add PC** → adres z kroku 2 → PIN, który pokaże Moonlight.
4. Na hoście zamień PIN na parę (pobierz najpierw repo — patrz
   [docs/INSTALL.md](docs/INSTALL.md), krok C):

   ```bash
   ./scripts/pair-client.sh 1234 moj-klient   # 1234 = PIN z Moonlight
   ```

5. W Moonlight otwórz **Desktop** i sprawdź obraz **oraz** mysz/klawiaturę.
   Coś nie gra? `./scripts/verify.sh` powie, co padło — a błąd zgłosisz
   jednym poleceniem (`scripts/ai-issue.sh`, opis w INSTALL.md, sekcja 5).

Chcesz najpierw tylko zobaczyć plan (bez zmian)?

```bash
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/bootstrap.sh -o /tmp/bootstrap.sh
sudo bash /tmp/bootstrap.sh --check
```

## Tryb Docker — gotowy obraz z panelem (bez konfiguracji)

Cały host w jednym kontenerze: **Sunshine + Tailscale + Xvfb + audio PipeWire**
plus ładny panel WWW (styl OpenCode, port `8080`) do logowania Tailscale
(z wyświetlonym IP dla Moonlighta), parowania PIN-em (z listą oczekujących
klientów i anulowaniem), instalacji **Steam** oraz **Prism Launcher** jednym
kliknięciem, a także podglądu logów (Docker/Sunshine/Tailscale/tunel/Steam/
Prism) i postępu instalacji. Obraz automatycznie generuje też tymczasowy URL
panelu przez Cloudflare Quick Tunnel (z tokenem), żeby otworzyć panel na
komputerze klienta **przed** logowaniem do Tailscale.

```bash
# WSL2 (Windows, GPU NVIDIA) — bez NVIDIA Container Toolkit:
docker compose -f docker-compose.yml -f docker-compose.wsl.yml up -d --build
# Linux z NVIDIA Container Toolkit:
docker compose up -d --build
```

Panel: <http://localhost:8080>

Szczegóły (docker run, wolumeny, zmienne `TS_AUTHKEY`/`PANEL_PASSWORD`/
`STREAMHOST_TUNNEL`, podgląd logów, parowanie i anulowanie, NVIDIA Container
Toolkit, WSL2): **[docs/DOCKER.md](docs/DOCKER.md)**.

## Co robi skrypt

| Etap | Działanie | Dlaczego tak |
|---|---|---|
| 1 | Detekcja dystrybucji, GPU, wirtualizacji, `/dev/uinput`, `/dev/net/tun` | jeden skrypt na różne maszyny |
| 2 | Instalacja pakietów (apt / dnf / pacman) | mapowanie nazw pakietów per dystrybucja |
| 3 | Sterownik GPU; przy braku — instalacja + **auto-wznowienie po reboocie** | obraz VM często nie ma drivera |
| 4 | `xorg.conf` z BusID z `nvidia-smi pci.bus_id` + start Xorg :0 z Openboxem | `AllowEmptyInitialConfiguration` + `UseEDID=false` = brak monitora |
| 5 | Audio: `module-null-sink` (monitor = źródło dla Sunshine) | headless nie ma karty dźwiękowej |
| 6 | Sunshine w wersji dobranej do sterownika | patrz „Pułapka CUDA" niżej |
| 7 | `udev` dla `/dev/uinput` | bez tego brak klawiatury/pada |
| 8 | **OpenCode** (agent AI) do `~/.opencode/bin` + symlink w `/usr/local/bin` | żeby na maszynie dało się od razu pracować |
| 9 | Tailscale (`TS_AUTHKEY` = bez przeglądarki) | NAT/brak publicznego UDP |
| 10 | Start usług systemd | wszystko `enabled` |
| 11 | Weryfikacja: glxinfo, porty, self-test NVENC | dowód, że kodowanie sprzętowe działa |

Wszystko jako usługi systemd (`enabled`), więc po restarcie VM wraca samo.

## Opcje

```bash
sudo bash bootstrap.sh                     # pełny setup (auto-detekcja środowiska)
sudo bash bootstrap.sh --check             # plan działania, nic nie zmienia
sudo bash bootstrap.sh --fps 120 --resolution 2560x1440   # tryb startowy
sudo bash bootstrap.sh --desktop auto      # + pulpit Wayland (Hyprland/sway) i Material You
sudo bash bootstrap.sh --desktop sway --hdr                        # wymuś sway, żądaj 10-bit
sudo bash bootstrap.sh --theme-seed '#2E7D6B' --theme-mode light   # paleta i jasność motywu
sudo bash bootstrap.sh --wallpaper ~/tapeta.jpg                    # własna tapeta
sudo bash bootstrap.sh --with-xonotic      # + darmowa gra testowa (Xonotic)
sudo bash bootstrap.sh --no-opencode       # bez agenta AI
sudo bash bootstrap.sh --skip-driver       # nie ruszaj sterownika GPU
sudo bash bootstrap.sh --with-benchmarks   # + GravityMark (Vulkan RT, ~190 MB)
sudo TS_AUTHKEY=tskey-auth-... bash bootstrap.sh   # Tailscale bez przeglądarki
```

Zawsze najpierw `--check` — pokazuje dystrybucję, profil, wybrany asset Sunshine,
kompozytor i **czego brakuje** (np. `/dev/uinput` w kontenerze) bez zmieniania systemu.

Po instalacji OpenCode wymaga jednorazowego logowania: `opencode auth login`
(albo zmienne `ANTHROPIC_API_KEY` / `OPENAI_API_KEY`). Uruchomienie: `opencode` w katalogu projektu.

## Pulpit Wayland + Material You (opcjonalnie)

`--desktop` zamienia headless Xorg na pulpit Wayland dla użytkownika `streamhost`
(sway nie startuje jako root). Szczegóły, tabela dystrybucji i troubleshooting:
**[docs/DESKTOP.md](docs/DESKTOP.md)**.

- **Hyprland** tam, gdzie jest w repo (Arch, Fedora, openSUSE, Debian 13+),
  **sway** jako fallback (Ubuntu 22.04/24.04, Debian 12) — `--desktop auto` wybiera sam.
- Motyw: paleta w OKLCH z koloru nasiona (domyślnie fiolet Material `#6750A4`),
  kontrast WCAG AA sprawdzany self-testem, tapeta-gradient PNG bez ImageMagick,
  Waybar, wofi, foot, GTK, powiadomienia mako.
- Streaming: Sunshine działa jako `streamhost`, `capture = wlr`, a `stream-mode.sh`
  ustawia wirtualne wyjście na **2× FPS klienta** (120 fps → 240 Hz).
- HDR jest **warunkowy**: Hyprland dostaje `bitdepth 10`, ale przy braku wsparcia
  skrypt głośno ostrzega i strumień leci SDR. X11 i sway zawsze SDR.

## Benchmarki (opcjonalnie)

`--with-benchmarks` instaluje [GravityMark](https://gravitymark.tellusim.com/) 1.89 — natywny
Linux/Vulkan benchmark z ray tracingiem — i dodaje trzy wpisy w Moonlight:

| Wpis | Co robi |
|---|---|
| `GravityMark RT (Vulkan)` | pełnoekranowy RT, FPS/info/sensory na ekranie |
| `GravityMark RT 4K (okno 3840x2160)` | rendering 4K w oknie (tryb 4K przez xrandr nie działa bez EDID) |
| `GravityMark Benchmark RT (auto)` | 1 przebieg, sam się zamyka, score w logu i `/tmp/gm_times.csv` |

Wyniki na RTX A4000 (tej maszynie): **1080p RT 25 732 pkt / 154 FPS**, **4K RT 14 298 pkt / 86 FPS**,
raster 1080p 177 FPS. Karta dobija do **140 W (power limit)** — czyli do maksimum.
Szczegóły: [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md).

## Wymagania

- Linux x86_64 (arm64: częściowo — Sunshine ma deb/rpm arm64), root, GPU z akceleracją
  (NVIDIA Turing+ dla NVENC, AMD/Intel dla VAAPI).
- **Ubuntu, Debian, Fedora, Arch, openSUSE** (apt / dnf / pacman / zypper).
  Testowane end-to-end: Ubuntu 24.04 + RTX A4000; pozostałe: dobór pakietów i assetu
  Sunshine zweryfikowany na żywo, instalacja nieprzetestowana na sprzęcie.
- Kontenery (Docker/LXC): najprościej **tryb Docker** — gotowy obraz
  `moonlight-streamhost` z panelem WWW ([docs/DOCKER.md](docs/DOCKER.md)).
  Ręczny bootstrap w kontenerze działa best-effort i wymaga
  `--device /dev/dri --device /dev/net/tun --cap-add NET_ADMIN` (ścieżka
  Xvfb/XTest nie potrzebuje `/dev/uinput` ani `/dev/input`; wariant Wayland
  wymaga obu — zob. [docs/CONTAINER.md](docs/CONTAINER.md)).
- **Publiczne UDP nie jest potrzebne** — cały ruch idzie przez Tailscale (hole punching albo DERP).
- Dla Moonlighta poza LAN: Tailscale na kliencie (PC/Android/iOS).

## Pułapka CUDA (ważne)

Sunshine buduje własne ffmpeg z CUDA. Jeśli wersja Sunshine jest nowsza niż sterownik:

```
Error: Couldn't create cuda stream: cudaErrorInsufficientDriver
Info: Found H.264 encoder: libx264 [software]   <-- cichy fallback na CPU
```

Skrypt sam wykrywa major wersji sterownika:

| Sterownik NVIDIA | Wersja Sunshine |
|---|---|
| ≥ 580 | najnowszy release |
| < 580 (np. 570.x) | `v2025.122.141614` (CUDA 12.x) |

Alternatywa: zainstalować `nvidia-driver-590` i użyć najnowszego Sunshine.

## Ograniczenia

- **AMD/Intel**: konfiguracja `modesetting` jest best-effort — headless może wymagać dummy pluga/EDID.
- **Sunshine poza apt**: Fedora/openSUSE dostają rpm, Arch `pkg.tar.zst`, a jako fallback
  wszędzie jest AppImage. Debian 12 (bookworm) nie ma deba w najnowszych release'ach —
  skrypt cofa się do `v2025.122.141614`.
- **Input**: wymaga `/dev/uinput`; jeśli kernel go nie ma (`modprobe uinput`), wirtualny pad nie powstanie.
- **HDR**: na Linuksie warunkowy — X11 headless i sway zawsze SDR; Hyprland
  dostaje 10-bit, ale HDR zależy też od klienta i capture `wlr`. Opcje HDR
  w Sunshine są w pełni obsługiwane na Windows.
- **Hyprland**: brak w repo Ubuntu 22.04/24.04 i Debiana 12 — `--desktop auto`
  wybiera tam sway. Wymuszenie Hyprlanda kończy się czytelnym błędem.
- Brak wsparcia dla AV1 na kartach bez tego enkodera (A4000: H.264/HEVC).

## Zmierzone wyniki (RTX A4000, VM w Oslo)

| Metryka | Wynik |
|---|---|
| NVENC 1080p60 | 6.3× realtime (~378 fps) |
| Moonlight | 1920x1080, 60 FPS, ~50 ms, HEVC |
| RTT do klienta (Wrocław) | 51 ms, połączenie DIRECT przez Tailscale |
| Upload / download | 346 / 208 Mbps |

Szczegóły i metody pomiaru: [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md).

## Większe GPU (4K z RT/PT)

A4000 dobija do swojego limitu 140 W — do path tracingu w 4K potrzebna jest karta klasy
RTX 4090 / 5090. Analiza cen i wydajności (z odczytem gpu.ai z 2026-12-14):
[docs/GPU-UPGRADE.md](docs/GPU-UPGRADE.md).

## Struktura repo

```
install.sh                # jednolinijkowy instalator (curl | sudo bash) — pobiera bootstrap, pyta o OpenCode
bootstrap.sh              # główny instalator (self-contained, też działa standalone)
docs/INSTALL.md           # instrukcja krok po kroku: instalacja, parowanie, input, zgłaszanie błędów
AGENTS.md                 # zasady dla agentów AI: dostęp do GitHuba, tożsamość commitów
docs/MEASUREMENTS.md      # pomiary RTX A4000 / Oslo — RTT, NVENC, VRAM, E2E
docs/GPU-UPGRADE.md       # 4090 / 5090 / L40S pod 4K RT/PT + ceny gpu.ai
docs/TROUBLESHOOTING.md   # typowe awarie i fixy
docs/DESKTOP.md           # pulpit Wayland: Hyprland/sway, Material You, HDR, start/stop
docs/DOCKER.md            # tryb Docker: gotowy obraz, panel WWW (Tailscale/PIN/Steam/Prism)
docs/CONTAINER.md         # Docker/LXC: urządzenia, LXC cgroups, wariant Wayland
docs/ROADMAP-NONVM.md     # plan: 5 dystrybucji, GUI, 120 fps, HDR (z weryfikacją źródeł)
scripts/verify.sh         # diagnostyka hosta (Xorg albo Wayland)
scripts/pair-client.sh    # parowanie PIN-em przez API Sunshine
scripts/measure-rtt.py    # RTT/jitter UDP-NTP
scripts/vram-fill.py      # test VRAM do maksimum
scripts/stream-mode.sh    # rozdzielczość/FPS dopasowana do klienta (xrandr/Hyprland/sway)
scripts/streamhost-session # sesja Wayland: kompozytor headless, D-Bus, audio, pasek
scripts/streamhost-panel.py # panel WWW trybu Docker (stdlib HTTP, Tailscale/PIN/Steam/Prism)
scripts/streamhost-panel.html # UI panelu w stylu OpenCode (ciemny motyw, akcent #fab283)
scripts/streamhost-apps.sh # instalator Steam/Prism + wpisy Sunshine dla trybu Docker
scripts/theme-material.py # paleta Material You (OKLCH), tapeta PNG, configi
scripts/ai-commit.sh      # commit z tożsamością modelu AI + współautorami
scripts/ai-identity.sh    # detekcja modelu, trailerery, lista .ai-agents
scripts/ai-issue.sh       # automatyczne tworzenie issue na GitHub z logów błędów
scripts/lint.sh           # lokalny lint
Dockerfile                # obraz trybu Docker (Sunshine, Tailscale, panel) albo bootstrap w kontenerze
docker-compose.yml        # gotowe uruchomienie trybu Docker (GPU, TUN, wolumeny, porty)
```

## Rozwiązywanie problemów

[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)

## Narzędzia

| Plik | Do czego |
|---|---|
| `scripts/measure-rtt.py` | RTT/jitter UDP-NTP do wybranych celów (ICMP bywa blokowany) |
| `scripts/vram-fill.py` | test alokacji VRAM do maksimum (wymaga `cupy-cuda12x`) |
| `scripts/stream-mode.sh` | ustawia tryb wyjścia wg `SUNSHINE_CLIENT_WIDTH/HEIGHT/FPS` (X11, Hyprland, sway) |
| `scripts/streamhost-session` | startuje headless kompozytor Wayland + D-Bus, audio, Waybar |
| `scripts/theme-material.py` | generuje paletę Material You i tapetę PNG (`--check` = self-test kontrastu) |
| `scripts/pair-client.sh` | parowanie klienta PIN-em przez API Sunshine |
| `scripts/verify.sh` | szybka diagnostyka hosta (X/Wayland, GL, NVENC, porty, Tailscale) |
| `scripts/ai-commit.sh` | commit z tożsamością modelu AI + współautorami z `.ai-agents` |
| `scripts/ai-identity.sh` | detekcja modelu, trailerery, zarządzanie listą współautorów |
| `scripts/ai-issue.sh` | tworzenie issue na GitHub z logami błędów (przez `gh` lub API) |
| `scripts/lint.sh` | lokalny lint: `bash -n`, `shellcheck`, `py_compile` |

## Licencja

MIT — patrz [LICENSE](LICENSE).
