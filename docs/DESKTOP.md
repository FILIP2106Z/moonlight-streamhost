# Pulpit Wayland: Hyprland / sway + Material You

Domyślna ścieżka (`sudo bash bootstrap.sh`) zostaje **bez zmian**: headless Xorg
na `:0`, Openbox, Sunshine jako root. To wariant sprawdzony end-to-end na VM
i nadal jest zalecany, jeśli nie potrzebujesz pulpitu albo HDR.

`--desktop` dodaje **opcjonalny** pulpit Wayland z motywem w stylu Androida
(Material You / Monet):

```bash
sudo bash bootstrap.sh --desktop auto      # Hyprland, jeśli jest; inaczej sway
sudo bash bootstrap.sh --desktop hyprland  # wymuś Hyprland
sudo bash bootstrap.sh --desktop sway      # wymuś sway (działa też na Ubuntu LTS)
sudo bash bootstrap.sh --desktop none      # jawnie Xorg (domyślne)
```

Motyw:

```bash
sudo bash bootstrap.sh --desktop auto \
  --theme-seed '#2E7D6B' \    # kolor nasiona (domyślnie fiolet Material #6750A4)
  --theme-mode dark \         # dark | light
  --wallpaper /ścieżka.jpg    # bez tego: gradient PNG generowany z palety
```

## Dlaczego czasem sway, a nie Hyprland

Hyprland nie jest w repo Ubuntu 22.04/24.04 (jest w Debianie trixie+, Archu,
Fedorze, openSUSE). Dlatego `--desktop auto` wybiera to, co da się zainstalować:

| Dystrybucja | `auto` daje | Uwaga |
|---|---|---|
| Arch, Fedora, openSUSE Tumbleweed, Debian 13+ | Hyprland | pełny efekt: blur, animacje, `bitdepth 10` |
| Ubuntu 22.04 / 24.04, Debian 12 | sway | brak HDR; reszta (Material You, Waybar, dynamiczny tryb) działa |

Wymuszenie `--desktop hyprland` na Ubuntu kończy się błędem z listą sprawdzonych
nazw pakietów — świadomie, żeby nie udawać, że się udało.

## Użytkownik `streamhost`

Sway **odmawia startu jako root** (twardy check w kodzie: „Unable to drop root”).
Dlatego cała sesja graficzna i Sunshine działają jako dedykowany użytkownik
systemowy `streamhost` (dom `/home/streamhost`). Xorg zostaje przy roocie.

Konsekwencje:

- hasło web UI Sunshine leży w `/home/streamhost/.sunshine_webui_pass`
  (`scripts/pair-client.sh` sam je znajduje w obu lokalizacjach),
- `stream-mode.sh` zapisuje stan w `$XDG_RUNTIME_DIR` (X11 dalej w `/var/lib/streamhost`),
- configi: `/home/streamhost/.config/{hypr,sway,waybar,wofi,foot,gtk-3.0}`.

## Co powstaje

| Element | Plik / mechanizm |
|---|---|
| paleta Material You | `scripts/theme-material.py` → `colors.env`, `hypr-colors.conf`, `sway-colors.conf`, `waybar.css`, `wofi.css`, `gtk.css`, `foot.ini` |
| tapeta | gradient PNG 1280×720 generowany czystym Pythonem (bez ImageMagick) |
| kompozytor | `streamhost-compositor.service` → `streamhost-session` |
| sesja | `streamhost-session`: D-Bus, PipeWire + `virtual_speaker`, Waybar, mako, swaybg |
| Sunshine | `sunshine.service` jako `streamhost`, `capture = wlr`, `output_name = HEADLESS-1` |
| tryb startowy | `/etc/streamhost/session.conf` (`COMPOSITOR`, `MODE`, `REFRESH`, `HDR`, `WALLPAPER`) |

`theme-material.py` liczy paletę w OKLCH i sprawdza kontrast WCAG AA
(`--check`: 14/14 palet). Sam generator jest w repo i pobierany przez bootstrap
(razem z `streamhost-session` i `stream-mode.sh`) do `/usr/local/lib/streamhost`.

## Dynamiczna rozdzielczość i 120+ fps

Sunshine wywołuje `stream-mode.sh` przy każdym połączeniu i przekazuje
`SUNSHINE_CLIENT_WIDTH/HEIGHT/FPS`. Skrypt:

- **X11**: `xrandr` + modeline z `cvt` (fallback: tabela wbudowana),
- **Hyprland**: `hyprctl keyword monitor "<out>,WxH@2×FPS,auto,1"`,
- **sway**: `swaymsg output <out> resolution WxH@2×FPSHz`.

Przy capture `wlr` wyjście ma odświeżać **≥1.5× szybciej niż stream**, żeby
kompozytor nie duplikował klatek — dlatego ustawiamy 2×. Klient 120 fps →
wirtualny monitor 240 Hz (4K@240 jest już wymagające; 1080p/1440p działa).

Test w tym repo (sway headless, kontener): 1920×1080@240, 2560×1440@240,
3840×2160@120/144 — `grim` (ta sama droga co capture `wlr`) przechwytuje klatki.

## HDR — warunkowo, z głośnym fallbackiem

`--hdr` **nie obiecuje** HDR. Skrypt:

- na X11: ostrzega, że headless Xorg tego nie obsłuży → strumień SDR,
- na sway: ostrzega, że sway nie ma przełącznika 10-bit → SDR,
- na Hyprland: ustawia `bitdepth,10` i `render { cm_enabled = true }`; w Sunshine
  włącza HEVC/AV1 Main10 (`hevc_mode = 3`, `av1_mode = 3`).

Nawet wtedy HDR zależy od klienta, capture `wlr` i sterownika. Opcje HDR
w Sunshine są zaimplementowane dla Windows; na Linuksie to eksperyment.
Dlatego domyślnie **nie** włączamy HDR i zawsze zostaje działający fallback SDR.

## Start / stop

Z systemd:

```bash
systemctl status streamhost-compositor sunshine
journalctl -u streamhost-compositor -f
cat /run/streamhost/session.env
```

Bez systemd (kontener):

```bash
/usr/local/bin/streamhost-start.sh
/usr/local/bin/streamhost-stop.sh
tail -f /run/streamhost/session.log
```

## Troubleshooting

| Objaw | Co sprawdzić |
|---|---|
| `Unable to drop root` | sesja musi działać jako `streamhost`, nie root |
| brak `HEADLESS-1` | `journalctl -u streamhost-compositor`; Hyprland: `hyprctl output create headless` |
| czarny obraz w Moonlight | `capture = wlr` w `sunshine.conf`, `output_name` zgodny z `swaymsg -t get_outputs` |
| „software renderer” | brak `/dev/dri` w kontenerze albo sterownika GPU |
| Waybar się nie pojawia | brak `waybar` w repo; `waybar` uruchamia `streamhost-session`, log w `session.log` |
| brak dźwięku | `pactl info` w sesji; PipeWire + `wireplumber` muszą być zainstalowane |
| HDR nie działa | oczekiwane na X11/sway; sprawdź klienta i `hevc_mode = 3` |
| brak myszy/klawiatury | warstwy: 1) Sunshine tworzy urządzenia? (`ls /dev/input/by-id \| grep -i sunshine`, `/dev/uinput` grupa `input` 0660) 2) kompozytor ma backend libinput? (sway: `WLR_BACKENDS=headless,libinput` przez seatd — sam `headless` urządzeń nie tworzy; `systemctl is-active streamhost-seatd`, log sesji `input:`) 3) kompozytor je widzi? (`./scripts/verify.sh`, sekcja Input). Kontener: `--device /dev/uinput --device /dev/input`; w kontenerze aktywacja seatd zwykle niedostępna — patrz CONTAINER.md |

## Czego nie robi

- nie zastępuje sterownika GPU — `--skip-driver` nadal działa,
- nie zmienia domyślnej ścieżki Xorg, dopóki nie podasz `--desktop`,
- nie instaluje Hyprlanda ze źródeł na Ubuntu (świadomie: to kruche),
- nie gwarantuje HDR na Linuksie.
