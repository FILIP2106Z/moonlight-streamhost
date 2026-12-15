# FINDINGS — kontener (Ubuntu 22.04, sway, RTX A4000) — audyt 2026-12-14/15

> Maszyna testowa jest jednorazowa (nie da się jej zatrzymać, tylko usunąć),
> więc ustalenia zapisujemy tu na bieżąco i wypychamy na `main`. Repo jest
> źródłem prawdy; odtworzenie środowiska: `docs/INSTALL.md`.

## Input w kontenerze typu „ten” — niemożliwy przez evdev/uinput (dowody)

Trzy niezależne blokady, żadna nie jest błędem repo:

1. `/dev/uinput` nie da się otworzyć **nawet jako root**
   (`Operation not permitted`, EPERM), mimo node `crw-rw-rw- root input`.
   `Seccomp: 2` (filtr aktywny), zestaw capability bez `CAP_SYS_ADMIN`
   (posiadane m.in. `CHOWN DAC_OVERRIDE KILL SETGID SETUID NET_BIND_SERVICE SYS_CHROOT MKNOD SETFCAP`).
   Sunshine w logu: `Failed to gain CAP_SYS_ADMIN`.
2. Brak **seat/VT**: bez systemd/logind i bez VT backend libinput nie wstanie.
   seatd (binarka obecna) nie działa, brak `/run/seatd.sock`; sway z
   `WLR_BACKENDS=headless,libinput` pada (`failed to add backend 'libinput'`),
   sesja wraca do samego `headless` — obraz jest, inputu nie ma
   (`swaymsg get_inputs` = 0 urządzeń).
3. `/dev/input` w kontenerze praktycznie pusty (brak `by-id/`).

Wniosek: w kontenerze nieprzywilejowanym z tym profilem seccomp **żadne**
uprawnienia/grupy/udev nie naprawią evdev — kernel odrzuca samo otwarcie.

## Obejście inputu: XTest zamiast uinput (hipoteza do potwierdzenia na żywo)

Analiza stringów `/usr/bin/sunshine` pokazuje **oba** backendy inputu:

- evdev: klasy `UinputMouse/UinputKeyboard/UinputGamepad/...`, ścieżki `/dev/input`
- X11: `XTestFakeButtonEvent`, komunikaty `XTest keyboard ...`

Czyli przy sesji X11 Sunshine wstrzykuje input przez **XTest** (czysty
protokół X, połączenie do serwera X) — bez `/dev/uinput`, bez `/dev/input`,
bez seatd/VT. Xvfb (unprivileged X server) w kontenerze spełnia te wymagania.
Plan testu: Xvfb `:99` + WM + Sunshine z `capture=x11` (ten sam katalog
konfiguracyjny = sparowanie Moonlighta zostaje), dowód: zmiana
`xdotool getmouselocation` po ruchu myszą klienta.

## Audio — przyczyny i nazwy sinków Sunshine

Log Sunshine przy połączeniu klienta:

```
Error: Couldn't set default-sink [sink-sunshine-stereo]: Not supported
Error: Unable to initialize audio capture. The stream will not have audio.
```

Nazwy sinków wyjęte ze stringów binarki Sunshine (istotne dla spatial audio):

- `sink-sunshine-stereo`
- `sink-sunshine-surround51`  (5.1)
- `sink-sunshine-surround71`  (7.1)

Ustalenia na żywo w kontenerze:

- demony `pipewire` i `pipewire-pulse` działają, ale **wireplumber nie żyje**
  (sesja loguje `audio: PipeWire nie odpowiada`);
- **brakuje binarki `pactl`** w instalacji Wayland — skrypt sesji zakłada,
  że jest (petla `pactl info` nigdy się nie udaje, sink `virtual_speaker`
  nigdy nie powstaje);
- Sunshine przy starcie próbuje **utworzyć** sink przez load-module
  (`null-sink args: sink-sunshine-st...` w stringach) i dostaje od
  pipewire-pulse `Not supported`.

Plan naprawy (uniwersalnej): pakiet z `pactl` w roli obowiązkowej dla trybu
Wayland; sesja/idempotentnie wstępnie tworzy sinki o powyższych nazwach
(stereo + 5.1 + 7.1) — przez `pactl load-module module-null-sink`, a gdy
backend odmówi module-load — przez `pw-cli create-node support.null-audio-sink`.
Wtedy Sunshine znajduje istniejący sink i tylko ustawia go jako domyślny.

## Co w tym środowisku działa (potwierdzone)

- Moonlight łączy się (`CLIENT CONNECTED`, `New streaming session started`),
  capture `wlr`, enkoder `hevc_nvenc` (i `h264_nvenc` wykryty), ~15 Mb/s
- sway headless 1920×1080 @120 Hz, tapeta Material You + waybar, `grim` działa
- `stream-mode.sh`: tryb przestawia się wg klienta, `--reset` OK, exit 0 także
  przy niedostępnym kompozytorze (prep-cmd nie zabija już sesji)
- GPU RTX A4000 widoczna, `/dev/dri` przepięte; Tailscale aktywny
- SSH/porty Sunshine 47984/47989/47990/48010 słuchają; WebUI localhost = 401

## Czego nie zmierzono / brak dowodu

-_realne_ FPS streamu (wyjście ustawiane na 120 Hz ≠ zmierzone 120 fps)
- Hyprland i HDR (brak binarki w Ubuntu 22.04), distro inne niż Ubuntu,
  input Wayland+seatd na natywnej VM z systemd

---

## Rozwiązanie wdrożone (2026-12-15)

### Audio (uniwersalne, w tym spatial 5.1/7.1)

Nowy helper `scripts/streamhost-audio.sh` (instalowany do `/usr/local/bin`
we wszystkich trybach):

- startuje sesyjny D-Bus → pipewire → (czeka na socket) → wireplumber →
  pipewire-pulse, w tej kolejności (inaczej wireplumber umiera);
- **naprawiony bug D-Busa**: `dbus-daemon … --print-address --print-pid`
  pada na dbusie 1.12 (`Invalid file descriptor: "--print-pid"`) — sesje
  nigdy nie miały busa, dlatego wireplumber nie żył. Poprawna forma:
  bez `--fork`, `--print-address=1` do pliku + `setsid`;
- idempotentnie tworzy sinki `sink-sunshine-stereo` (2ch),
  `sink-sunshine-surround51` (6ch), `sink-sunshine-surround71` (8ch).
  Klucz: **jawne mapy kanałów** (`front-left,front-right,…`) — forma
  `channel_map=5.1` pipewire-pulse odrzuca (`Invalid argument`).
  Fallback bez module-load: `pw-cli create-node support.null-audio-sink`;
- tryb `--sinks-only` dla systemowego PulseAudio (natywny Xorg: ExecStartPre
  w unitcie Sunshine) — ten sam zestaw sinków, spatial audio od razu;
- bootstrap instaluje rolę `pactl` (pulseaudio-utils/libpulse) — wcześniej
  `pactl` w instalacji Wayland/kontener po prostu brakowało.

Dowód na żywo: `pactl list short sinks` = 3 sinki Sunshine (2/6/8ch),
monitory źródeł istnieją, `set-default-sink sink-sunshine-stereo` OK,
wireplumber zostaje przy życiu po naprawie D-Busa.

### Input w kontenerze: Xvfb + XTest (omijamy evdev całkowicie)

- Sunshine w sesji X11 wstrzykuje mysz/klawiaturę przez **XTest** —
  bez `/dev/uinput`, `/dev/input`, seatd i VT. Dowód mechanizmu: `xdotool`
  (te same wywołania XTest) porusza kursorem Xvfb i wpisuje tekst do
  xterm (zrzut `xwd` pokazał `XTEST-KEYBOARD-OK` w terminalu).
- Kontenerowy start Xorg w bootstrapie używa teraz **Xvfb `:99`**
  (czysty userspace, użytkownik `streamhost`) zamiast Xorg dummy jako
  root (ten wymaga VT i w Dockerze nie wstaje); fallback na legacy Xorg :0.
- **Pułapki traya Qt znalezione po drodze** (każda zabija czysty start X11):
  1. brak pluginu platformy `xcb` — potrzebny pakiet `qt6-qpa-plugins`
     (Debian/Ubuntu; Fedora `qt6-qtbase-gui`, Arch `qt6-base`) — dodany
     jako rola `qpa` w trybie xorg;
  2. brak `org.kde.StatusNotifierWatcher` na sesyjnym D-Busie — repo ma
     teraz `scripts/streamhost-sni.py` (minimalny watcher, python3-dbus),
     startowany w skrypcie kontenerowym przed Sunshine.
- Dodatkowo: `python3-xlib` poller kursora (`query_pointer`) służy jako
  niezależny dowód ruchu myszą klienta Moonlight.

### Co oznacza dla wyboru trybu

- **Kontener + input**: tryb Xorg (domyślny, bez `--desktop`) → Xvfb/XTest.
  Urządzenia hosta potrzebne: tylko `/dev/dri` (NVENC). `/dev/uinput`
  i `/dev/input` **niepotrzebne**.
- **Kontener + Wayland**: obraz działa, input martwy (seat/VT/seccomp)
  — bez zmian, patrz sekcje wyżej.
- **Natywnie (VM/bare metal)**: bez zmian — Xorg/XTest albo Wayland+seatd.

### POTWIERDZONE z prawdziwym klientem Moonlight (2026-12-15, ~00:10 UTC)

Użytkownik połączył się Moonlightem do hosta Xvfb/XTest i potwierdził
działanie („kurwa działa"). Dowody z tej samej sesji (log Sunshine
X11, `/home/streamhost/.config/sunshine/sunshine.log`):

- `00:10:40.448 CLIENT CONNECTED` → `Screencasting with X11`,
  enkoder `hevc_nvenc`, bitrate ~15 Mb/s, sesja do `00:10:46.210`;
- **mysz działa**: niezależny poller `query_pointer` widział w oknie
  sesji ruch kursora Xvfb (960,540 → 631,340 → 829,458 → 927,489…),
  synchronicznie z połączeniem klienta — to nie `xdotool`;
- **audio działa (stereo)**: `Found default monitor by name:
  sink-sunshine-stereo.monitor` + `Opus initialized: 48 kHz,
  2 channels` — i **zero** błędów `Couldn't set default-sink` /
  `Unable to initialize audio capture` w sesji X11 (w sesji Wayland
  te błędy były przy każdym połączeniu);
- klawiatura przez XTest: udowodniona mechanicznie (`xdotool type`
  w xterm, sekcja wyżej) i potwierdzona przez użytkownika. W drugiej
  sesji — już na stosie zregenerowanym bootstrapem (00:17:32–48) —
  zachowano pełne dowody z prawdziwego klienta: zrzut xterm
  z wpisanym i wykonanym `echo TEST_KLAWIATURA` (output
  `TEST_KLAWIATURA` widoczny na ekranie), ruch kursora z pollera
  (1058,461 → 746,413 → 509,335) oraz ten sam czysty zapis audio
  (monitor sinka znaleziony, Opus 48 kHz/2ch, brak błędów sinka);
- spatial 5.1/7.1: sinki istnieją (2/6/8ch), ale ta konkretna sesja
  klienta negocjowała stereo — dźwięk przestrzenny wymaga klienta
  z ustawionym wyjściem 5.1/7.1.

Wniosek: w kontenerze nieprzywilejowanym **sterowanie działa przez
Xvfb/XTest**, audio przez wstępnie utworzone sinki PipeWire — bez
`/dev/uinput`, `/dev/input`, seatd i VT. Tryb Wayland w kontenerze
zostaje bez inputu (patrz blokady wyżej); natywnie bez zmian.

Uwaga o trwałości sinków (wyjaśniona): po rozłączeniu klienta lista
sinków zwracała pusty wynik — sinki znikają przy cleanupie sesji,
ale w bezczynności trzymają się godzinami. Rozwiązanie: prep-cmd
(`scripts/stream-mode.sh`, wykonywany przez Sunshine przed każdą
sesją aplikacji Desktop/Terminal/Xonotic) woła teraz
`streamhost-audio.sh --sinks-only`, który odtwarza brakujące sinki.
Udowodnione symulacją: ręczne `pactl unload-module` sinka 7.1,
potem jeden przebieg prep-cmd → sink odtworzony (nowy id), exit 0.

**Regeneracja maszyny z samego repo (2026-12-15, 00:14–00:16 UTC)** —
cały stan odtworzony przez `bootstrap.sh --skip-driver` (rc=0,
`--check` wcześniej czysty): krok 10 wygenerował
`/usr/local/bin/streamhost-start.sh` (Xvfb `:99`) i uruchomił go
idempotentnie. Potem pełny cykl `streamhost-stop.sh` →
`streamhost-start.sh` wyłącznie wygenerowanymi skryptami: nowy Xvfb,
watcher `streamhost-sni.py` z repo przejął
`org.kde.StatusNotifierWatcher`, openbox, Sunshine (porty
47984/47989/47990 słuchają, Web UI odpowiada 401, `hevc_nvenc` OK),
sinki stereo/5.1/7.1 obecne (verify.sh: audio 3/3 OK). Kredensjały
i parowanie użytkownika `streamhost` nietknięte — wpis
„New credentials" w logu bootstrapa pochodzi z osobnego testowego
Sunshine roota (test NVENC: OK). Dwa niegroźne artefakty tej
hybrydowej maszyny testowej: ostrzeżenie traya Qt przy starcie X11
(„System tray is not initialized") — kosmetyczne, poprzedni proces
z tym samym wpisem obsługiwał sesję klienta; oraz stary sway
z sesji Wayland wciąż działający obok Xvfb (verify.sh pokazuje
wtedy tryb wayland — na czystej instalacji działa jeden stos).
