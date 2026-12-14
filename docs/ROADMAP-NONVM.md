# Roadmap: środowiska inne niż VM, 120 fps, HDR, GUI

Dokument roboczy. Wszystkie twierdzenia poniżej są zweryfikowane u źródła (link/komenda
w nawiasie), a nie „z pamięci". Data: 2026-12-14.

Cel: `bootstrap.sh` ma działać **szybciej**, obsługiwać **5 dystrybucji** (Ubuntu, Debian,
Fedora, Arch, openSUSE) także **w kontenerze**, dawać **lekkie GUI** (Hyprland + Material You),
streaming **120+ fps**, **HDR** i **dynamiczną rozdzielczość zależną od klienta**.

---

## 1. Fakty zweryfikowane (to na nich stoi cały plan)

| # | Fakt | Źródło |
|---|---|---|
| F1 | Sunshine ma capture `wlr` i **wprost wspiera wirtualne wyjścia w Hyprland**: „It is possible to capture virtual displays in e.g. Hyprland using this method" | docs Sunshine, sekcja `capture` |
| F2 | Przy `wlr` zalecane jest wyjście odświeżane **≥1.5× szybciej niż stream** („a virtual display at twice the stream's frame rate qualifies") → **240 Hz dla 120 fps** | jw. |
| F3 | Sunshine przekazuje do `prep-cmd` zmienne **`SUNSHINE_CLIENT_WIDTH`, `_HEIGHT`, `_FPS`, `_HDR`**, `_NAME`, `_AUDIO_CONFIGURATION`, `_GCMAP`, `_ENABLE_SOPS`, `_HOST_AUDIO`, `_SURROUND_PARAMS` | źródła Sunshine (`src/process.cpp`) |
| F4 | Hyprland używa aquamarine, która ma **backend headless** (`src/backend/Headless.cpp`); Hyprland rejestruje go jako `REQUEST_MANDATORY`, DRM jako „if available" | `Hyprland/src/Compositor.cpp` |
| F5 | Konfiguracja Sunshine **nie ma już opcji `fps` ani `min_fps_factor`**. Są: `minimum_fps_target`, `max_stream_resolution`, `output_name`, `hevc_mode`, `av1_mode` | docs Sunshine, lista opcji |
| F6 | HDR w konfiguracji Sunshine to opcje `dd_*` (**Windows / virtual display driver**) + `fp16_sdr_gamma_encoded` („Applies to Windows only"). Na Linuksie HDR zależy od capture i tego, czy wyjście faktycznie jest w HDR | docs Sunshine |
| F7 | Release 2026.914.233613 zawiera: deb (`ubuntu22.04/24.04/26.04/26.10`, `debiantrixie`), rpm (`fc43–46`, `suse.lp160/tw`), `pkg.tar.zst` (Arch), AppImage, Flatpak, apk (Alpine), deb/rpm **arm64** | GitHub API, 43 assety |
| F8 | **Debian 12 nie ma deba** w najnowszym release. Ostatni z `bookworm` to `v2025.122.141614` (asset `sunshine-debian-bookworm-amd64.deb`) | GitHub API |
| F9 | Tagi Sunshine mają prefiks `v` (`v2026.914.233613`); stary schemat nazw assetów to `sunshine-ubuntu-24.04-amd64.deb`, nowy `sunshine_2026.914.233613-1+ubuntu24.04_amd64.deb` | GitHub API |
| F10 | Hyprland w repo: Arch 0.57.2, openSUSE Tumbleweed 0.57.2, Debian 13 backports 0.55.2, Fedora 40–42 (stare 0.37–0.45), **Ubuntu: dopiero od 25.04** — 22.04 i 24.04 **nie mają pakietu** | Repology API |
| F11 | Ta maszyna (kontener): Ubuntu 22.04, PID 1 = `sh`, **brak systemd**, brak `/dev/uinput`, `/dev/net/tun`, `/dev/fuse`; jest `/dev/dri` (A4000, driver 595.99.02) | `systemd-detect-virt`, `ls /dev` |

### Co z tego wynika

- **120 fps jest realne** — ale nie przez `fps = 120` w configu (ta opcja nie istnieje, F5).
  Klient żąda 120 fps → Sunshine ustawia `SUNSHINE_CLIENT_FPS` → `prep-cmd` przełącza wyjście
  na 120 Hz (i 240 Hz dla wirtualnego, F2) → `wlr`/`kms` łapie klatki bez duplikatów.
- **Dynamiczna rozdzielczość jest realna** — to dokładnie `SUNSHINE_CLIENT_WIDTH/HEIGHT` (F3)
  w `prep-cmd`; nie trzeba nic zgadywać ani trzymać listy trybów.
- **HDR jest warunkowy** (F6). Nie da się go „włączyć opcją" na Linuksie. Realne ścieżki:
  prawdziwe HDR-owe wyjście + `kms`, albo dummy plug z HDR EDID. Na X11 headless — nie.
- **Hyprland na Ubuntu LTS to problem** (F10): 22.04/24.04 nie mają pakietu. Budowanie ze
  źródeł ciągnie ~10 zależności (aquamarine, hyprutils, hyprlang, hyprcursor, hyprgraphics,
  hyprwayland-scanner) i jest sprzeczne z „ma działać szybciej".

---

## 2. Macierz wykonalności per dystrybucja

| Dystrybucja | Sunshine | Hyprland | HDR |
|---|---|---|---|
| **Ubuntu 24.04 / 26.04** | deb z release (F7) ✅ | ❌ brak pakietu (F10) → sway/kompilacja | tylko kms + realne HDR |
| **Ubuntu 22.04** | deb `ubuntu22.04` ✅ | ❌ | ❌ |
| **Debian 13 (trixie)** | deb `debiantrixie` ✅ | backports 0.55.2 ✅ | tylko kms |
| **Debian 12 (bookworm)** | tylko stary release `v2025.122.141614` (F8) ⚠️ | ❌ | ❌ |
| **Fedora 43–46** | rpm ✅ | repo ma stare 0.37–0.45 (F10) ⚠️ | tylko kms |
| **Arch** | `pkg.tar.zst` ✅ | 0.57.2 ✅ | tylko kms |
| **openSUSE TW** | rpm `suse.tw` ✅ | 0.57.2 ✅ | tylko kms |
| **Kontener (Docker/LXC)** | AppImage/deb ✅, ale **bez `/dev/uinput` nie ma inputu** (F11) | headless backend (F4) ✅ | ❌ |

---

## 3. Kierunek techniczny

### 3.1 Szybkość (faza 1)

Co realnie skraca czas (kolejność wg zysku):

1. **Równoległe pobieranie** — dziś Sunshine, Tailscale i OpenCode lecą sekwencyjnie po
   instalacji pakietów. Da się odpalić pobieranie w tle **przed** `apt-get install` i tylko
   „dokleić" instalację z lokalnego pliku.
2. **`apt-get update` tylko gdy nieświeży** (`/var/lib/apt/lists` młodsze niż 30 min → pomiń).
3. **`--no-install-recommends`** na apt (mniej pakietów = mniej czasu i mniej konfliktów).
4. **Cache odpowiedzi GitHub API** w `$STATE_DIR/cache` (limit 60 req/h na współdzielonym IP).
5. **Zamiana `sleep 4` / `sleep 5` na pollowanie warunku** (X socket, port 47989).
6. **Jeden `daemon-reload`** zamiast dwóch.

### 3.2 Pięć dystrybucji (faza 1)

Zamiast sztywnych list pakietów per rodzina — **warstwy pakietów oparte na rolach**:

```
ROLA="x11-utils xorg-x11-utils xorg-xdpyinfo"   # pierwsza dostępna w tej dystrybucji
ROLA="mesa-utils mesa-demos Mesa-demo-x"
```

`pkg_install_role` sprawdza dostępność w lokalnym metadanych (`apt-cache show`,
`pacman -Si`, `dnf list`, `zypper info`) i instaluje pierwszy trafiony. To samoobsługujące
się przy zmianach nazw w dystrybucjach — nie trzeba znać tabeli na pamięć.

Instalacja Sunshine per rodzina:

| Rodzina | Metoda | Fallback |
|---|---|---|
| apt | deb z release, dobrany do kodnamu | stary release dla bookworm → AppImage |
| dnf | `dnf install ./sunshine-*.rpm` (rozwiązuje zależności) | AppImage |
| pacman | `pacman -U sunshine-*.pkg.tar.zst` | AppImage |
| zypper | `zypper install ./sunshine-*.rpm` | AppImage |
| kontener bez systemd | AppImage + skrypt start/stop | — |

### 3.3 GUI: Hyprland + Material You (faza 2)

„Android 17 z Monet" → w praktyce **Material 3 / Material You** (dynamiczny kolor
z tapety). Android 17 jako taki jeszcze nie istnieje (w 2026 aktualny jest 16), więc
traktuję to jako styl, nie wersję systemu.

Stack, który to daje:

| Element | Rola |
|---|---|
| `hyprland` | kompozytor (Wayland, headless backend — F4) |
| `hyprpaper` | tapeta (źródło kolorów) |
| `matugen` | generuje paletę Material You z tapety (to jest „Monet") |
| `hyprpanel` lub `waybar` | pasek w stylu Material 3 |
| `adw-gtk3` + `libadwaita` | spójny wygląd apek GTK |
| `wofi` / `rofi-wayland` | launcher |

Fallback dla Ubuntu LTS (F10): **sway** (jest wszędzie) + `waybar` + `matugen`.
Ten sam wygląd, inny kompozytor — Sunshine łapie oba przez `wlr`.

### 3.4 120 fps i dynamiczna rozdzielczość (faza 3)

`prep-cmd` woła `scripts/stream-mode.sh`, który dostaje od Sunshine:

```
SUNSHINE_CLIENT_WIDTH, SUNSHINE_CLIENT_HEIGHT, SUNSHINE_CLIENT_FPS, SUNSHINE_CLIENT_HDR
```

i ustawia dokładnie taki tryb (Hyprland: `hyprctl keyword monitor`, X11: `xrandr --newmode`
z wyliczonym modeline). Na wyjściu wirtualnym tryb = 2× FPS klienta (F2), a Sunshine
koduje z `fps = <żądany przez klienta>`.

### 3.5 HDR (faza 4)

Uczciwie: **nie da się obiecać**. Plan:

1. `--hdr` ustawia 10-bit: `hevc_mode`/`av1_mode` na Main10, wyższy `max_bitrate`.
2. Skrypt **wykrywa**, czy ścieżka hosta może HDR (kms + HDR-owe wyjście / dummy plug
   z HDR EDID). Jeśli nie — **głośne ostrzeżenie i fallback do SDR**, zamiast wyprawek.
3. Dokumentacja: co kupić (dummy plug HDR) i czego nie da się zrobić na X11.

---

## 4. Decyzje do potwierdzenia

1. **Pięć dystrybucji** = Ubuntu, Debian, Fedora, Arch, openSUSE? (tak zakładam)
2. **Hyprland na Ubuntu 24.04**: (a) sway jako fallback, (b) kompilacja Hyprland ze źródeł,
   (c) tylko profile gdzie jest pakiet. Rekomendacja: **(a)**.
3. **Kontener**: pełny streaming wymaga `--device /dev/uinput --device /dev/net/tun --device /dev/dri`.
   Czy dopisać gotową komendę `docker run` do dokumentacji? Rekomendacja: **tak**.
4. **HDR**: akceptujemy „warunkowy + fallback do SDR"? Rekomendacja: **tak**.
