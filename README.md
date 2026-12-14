# moonlight-streamhost

Jednokomendowy bootstrap hosta streamingu gier: **GPU w chmurze → Sunshine → Tailscale → Moonlight**.

Skrypt stawia kompletne, działające środowisko na świeżej maszynie z GPU (VM lub bare metal):
headless Xorg, kodowanie sprzętowe (NVENC / VAAPI), virtualny pad przez `/dev/uinput`,
wirtualne wyjście audio i tunel Tailscale — bez klienta VPN na routerze.

```bash
# wersja z repo (zawsze najnowsza)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/bootstrap.sh -o bootstrap.sh
sudo bash bootstrap.sh --with-xonotic
```

Po ~5–10 minutach masz host widoczny w Moonlight. Parowanie:

```bash
# PIN pokazuje Moonlight po dodaniu hosta
curl -sk -u admin:$(cat /root/.sunshine_webui_pass) \
  -X POST https://127.0.0.1:47990/api/pin \
  -H 'Content-Type: application/json' -d '{"pin":"1234","name":"moj-klient"}'
```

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
sudo bash bootstrap.sh                     # pełny setup (z OpenCode)
sudo bash bootstrap.sh --with-xonotic      # + darmowa gra testowa (Xonotic)
sudo bash bootstrap.sh --no-opencode       # bez agenta AI
sudo bash bootstrap.sh --skip-driver       # nie ruszaj sterownika GPU
sudo bash bootstrap.sh --with-benchmarks   # + GravityMark (Vulkan RT, ~190 MB)
sudo TS_AUTHKEY=tskey-auth-... bash bootstrap.sh   # Tailscale bez przeglądarki
```

Po instalacji OpenCode wymaga jednorazowego logowania: `opencode auth login`
(albo zmienne `ANTHROPIC_API_KEY` / `OPENAI_API_KEY`). Uruchomienie: `opencode` w katalogu projektu.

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

- Linux x86_64, root, GPU z akceleracją (NVIDIA Turing+ dla NVENC, AMD/Intel dla VAAPI).
- Ubuntu 22.04/24.04/26.04, Debian 12/13, Fedora, Arch (testowane: Ubuntu 24.04 + RTX A4000).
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
| < 580 (np. 570.x) | `2025.122.141614` (CUDA 12.x) |

Alternatywa: zainstalować `nvidia-driver-590` i użyć najnowszego Sunshine.

## Ograniczenia

- **AMD/Intel**: konfiguracja `modesetting` jest best-effort — headless może wymagać dummy pluga/EDID.
- **Sunshine poza apt**: dla Fedory/Archa skrypt nie instaluje Sunshine automatycznie (brak oficjalnego pakietu) — komunikat i instrukcja.
- **Input**: wymaga `/dev/uinput`; jeśli kernel go nie ma (`modprobe uinput`), wirtualny pad nie powstanie.
- Brak wsparcia dla HDR/AV1 na kartach bez tych enkoderów (A4000: H.264/HEVC).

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
bootstrap.sh              # jedyny plik potrzebny na nowej VM (self-contained)
AGENTS.md                 # zasady dla agentów AI: dostęp do GitHuba, tożsamość commitów
docs/MEASUREMENTS.md      # pomiary RTX A4000 / Oslo — RTT, NVENC, VRAM, E2E
docs/GPU-UPGRADE.md       # 4090 / 5090 / L40S pod 4K RT/PT + ceny gpu.ai
docs/TROUBLESHOOTING.md   # typowe awarie i fixy
scripts/verify.sh         # diagnostyka hosta
scripts/pair-client.sh    # parowanie PIN-em przez API Sunshine
scripts/measure-rtt.py    # RTT/jitter UDP-NTP
scripts/vram-fill.py      # test VRAM do maksimum
scripts/ai-commit.sh      # commit z tożsamością modelu AI + współautorami
scripts/ai-identity.sh    # detekcja modelu, trailerery, lista .ai-agents
scripts/lint.sh           # lokalny lint
```

## Rozwiązywanie problemów

[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)

## Narzędzia

| Plik | Do czego |
|---|---|
| `scripts/measure-rtt.py` | RTT/jitter UDP-NTP do wybranych celów (ICMP bywa blokowany) |
| `scripts/vram-fill.py` | test alokacji VRAM do maksimum (wymaga `cupy-cuda12x`) |
| `scripts/pair-client.sh` | parowanie klienta PIN-em przez API Sunshine |
| `scripts/verify.sh` | szybka diagnostyka hosta (X, GL, NVENC, porty, Tailscale) |
| `scripts/ai-commit.sh` | commit z tożsamością modelu AI + współautorami z `.ai-agents` |
| `scripts/ai-identity.sh` | detekcja modelu, trailerery, zarządzanie listą współautorów |
| `scripts/lint.sh` | lokalny lint: `bash -n`, `shellcheck`, `py_compile` |

## Licencja

MIT — patrz [LICENSE](LICENSE).
