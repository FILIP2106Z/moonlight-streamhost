# Kontenery (Docker / LXC)

Host streamingu **da się** uruchomić w kontenerze, ale kontener musi dostać trzy
urządzenia i jedną capability. Bez nich skrypt zadziała częściowo — i `--check`
powie dokładnie czego brakuje, zamiast kończyć się tajemniczym błędem.

## Co jest potrzebne i dlaczego

| Zasób | Do czego | Co się dzieje bez tego |
|---|---|---|
| `--gpus all` (albo `--device /dev/dri`) | akceleracja GPU, NVENC/VAAPI | brak sprzętowego kodowania, `glxinfo` nie działa |
| `--device /dev/uinput` | wirtualny pad i klawiatura (**tylko ścieżka evdev**: Wayland/xorg natywny) | w trybie Wayland: **brak sterowania** (obraz jest, input nie). W trybie kontenerowym Xvfb/XTest **niepotrzebne** |
| `--device /dev/input` | urządzenia wejścia dla kompozytora (ścieżka evdev) | Wayland: kompozytor nie czyta wirtualnych inputów Sunshine. Xvfb/XTest: niepotrzebne |
| `--device /dev/net/tun` + `--cap-add NET_ADMIN` | Tailscale | brak dostępu zdalnego (zostaje sieć lokalna) |
| `--device /dev/snd` (opcjonalnie) | audio | niepotrzebne — dźwięk robi wirtualny stos PipeWire w kontenerze (sinki Sunshine stereo/5.1/7.1), patrz niżej |

Kontener **nie potrzebuje** systemd. Jeśli PID 1 nie jest systemd, bootstrap
zamiast unitów generuje `streamhost-start.sh` / `streamhost-stop.sh`.

## Uruchomienie

Najprościej użyć gotowego obrazu z panelem WWW — patrz
[docs/DOCKER.md](DOCKER.md) (`docker compose up -d --build`, panel na `:8080`).
Poniżej ręczna ścieżka bootstrapu w kontenerze (do debugowania / własnych obrazów):

```bash
docker build -t moonlight-streamhost .

docker run -d --name streamhost --gpus all \
  --device /dev/dri \
  --device /dev/uinput \
  --device /dev/input \
  --device /dev/net/tun \
  --cap-add NET_ADMIN \
  -p 47984-47990:47984-47990/tcp \
  -p 47984-47990:47984-47990/udp \
  -p 48010:48010/tcp \
  -p 48010:48010/udp \
  moonlight-streamhost
```

Potem setup i start:

```bash
docker exec -it streamhost bash -lc 'cd /opt/streamhost && ./bootstrap.sh --skip-driver'
docker exec -it streamhost /usr/local/bin/streamhost-start.sh
```

Zanim cokolwiek zainstalujesz, sprawdź plan:

```bash
docker exec -it streamhost bash -lc 'cd /opt/streamhost && ./bootstrap.sh --check'
```

## Przykładowy wynik `--check` (kontener bez urządzeń)

Ten projekt był rozwijany w kontenerze Docker (Ubuntu 22.04, A4000, driver 595.99.02)
i realny wynik jest taki:

```
środowisko  : container (wirtualizacja: docker, kontener: docker, systemd: NIE)
GPU         : NVIDIA RTX A4000 (driver 595.99.02)
urządzenia  : uinput=0 tun=0 dri=1

  Sunshine:
    tag            v2026.914.233613
    typ pakietu    deb
    URL            .../sunshine_2026.914.233613-1%2Bubuntu22.04_amd64.deb

  Braki w tym środowisku:
    - /dev/uinput: brak wirtualnego pada/klawiatury (dodaj --device /dev/uinput)
    - /dev/net/tun: brak Tailscale (dodaj --device /dev/net/tun --cap-add NET_ADMIN)
    - brak systemd: usługi będą startować skryptami, nie przez systemctl
```

## LXC / Proxmox

LXC nie ma `--device` w rozumieniu Dockera — urządzenia dodaje się przez `cgroup`
allow + bind mount:

```bash
# na hoście Proxmox (CTID = id kontenera)
echo 'lxc.cgroup2.devices.allow: c 10:200 rwm' >> /etc/pve/lxc/CTID.conf   # /dev/net/tun
echo 'lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file 0 0' >> /etc/pve/lxc/CTID.conf
echo 'lxc.cgroup2.devices.allow: c 10:223 rwm' >> /etc/pve/lxc/CTID.conf   # /dev/uinput
echo 'lxc.mount.entry: /dev/uinput dev/uinput none bind,create=file 0 0' >> /etc/pve/lxc/CTID.conf
```

Do GPU: `lxc.cgroup2.devices.allow: c 195:* rwm` + bind `/dev/nvidia*` i `/dev/dri/*`.

## Czego w kontenerze nie zrobisz

- **HDR** — wymaga KMS capture z realnym HDR-owym wyjściem, a nie wirtualnego framebuffera.
  Wyjątek: wirtualne wyjście Hyprland z `bitdepth 10` potrafi oddać 10-bitowy obraz do
  capture `wlr`, ale klient i tak musi obsłużyć HDR — traktuj to jako eksperyment.
- **Zmiana rozdzielczości bez Xorg/Waylanda** — jeśli nie ma żadnego kompozytora,
  `stream-mode.sh` nie ma czym sterować.
- **Tailscale bez `NET_ADMIN`** — `tailscale up` zwróci błąd o uprawnieniach.

## Wayland w kontenerze (sway + Material You)

Kontener nie potrzebuje Xorga, żeby streamować: bootstrap z `--desktop auto`
stawia **sway** z backendem `headless,libinput` (Ubuntu 24.04 nie ma Hyprlanda
w repo, więc `auto` wybiera sway). Sesja działa jako użytkownik `streamhost`,
bo sway odmawia startu jako root.

> **Input w kontenerze (Wayland):** backend libinput wymaga aktywacji seat
> (seatd + VT). Kontener zwykle VT nie ma, więc aktywacja seatd się nie uda,
> a sesja po komunikacie `backend libinput niedostępny` przejdzie na sam
> `headless` — obraz będzie działał, mysz/klawiatura nie. W Dockerze do
> sterowania używaj ścieżki Xorg (domyślnej); Wayland z inputem wymaga
> natywnego hosta z systemd+seatd (VM/bare metal).

```bash
docker exec -it streamhost bash -lc 'cd /opt/streamhost && ./bootstrap.sh --desktop auto --skip-driver'
```

Wymagania:

- `--device /dev/dri` (albo `--gpus all`) — bez tego kompozytor działa na
  llvmpipe (software), co wystarcza do pulpitu, ale nie do 120 fps.
- `--device /dev/uinput --device /dev/input` — nadal potrzebne do sterowania
  z Moonlight; sesja Wayland nie zmienia tej potrzeby (wykrywalność urządzeń
  w kontenerze: patrz uwaga o seat wyżej).
- Brak systemd → bootstrap generuje `streamhost-start.sh`, który uruchamia
  `streamhost-session` (kompozytor) i Sunshine jako `streamhost`.

Sprawdzenie po starcie:

```bash
docker exec -it streamhost /usr/local/bin/streamhost-start.sh
docker exec -it streamhost bash -lc 'cat /run/streamhost/session.env'
docker exec -it streamhost bash -lc '. /run/streamhost/session.env && swaymsg -t get_outputs -r | head'
```

Uwaga: `stream-mode.sh` przy capture `wlr` ustawia **2× FPS klienta** na wyjściu
(120 fps streamu → 240 Hz wirtualnego monitora), więc wariant 4K@120 wymaga
sprawnego GPU; na samym CPU to nie wyjdzie.

## Input w kontenerze: Xvfb + XTest (ścieżka zalecana do sterowania)

W kontenerze nieprzywilejowanym evdev jest martwy niezależnie od repo:
seccomp/cgroup odrzuca otwarcie `/dev/uinput` (nawet rootowi), a brak VT
uniemożliwia aktywację seat dla backendu libinput. Dowody i pełny audyt:
[docs/FINDINGS-CONTAINER-2026-12.md](FINDINGS-CONTAINER-2026-12.md).

Obejście: **tryb Xorg w kontenerze nie używa już Xorg dummy jako root**,
tylko **Xvfb `:99`** (czysty userspace, użytkownik `streamhost`). Sunshine
w sesji X11 wstrzykuje mysz i klawiaturę przez **XTest** — protokół X,
zupełnie bez `/dev/uinput`, `/dev/input`, seatd i VT. Kontener potrzebuje
wtedy tylko `--device /dev/dri` (NVENC); urządzenia wejścia hosta są zbędne.

```bash
# instalacja w kontenerze: tryb Xorg jest domyślny (bez --desktop)
docker exec -it streamhost bash -lc 'cd /opt/streamhost && ./bootstrap.sh --skip-driver'
docker exec -it streamhost /usr/local/bin/streamhost-start.sh
# wynik: streamhost: X=99(ok) sunshine=ok
```

Uwagi praktyczne (każda z tych pułapek zabija czysty start X11 — wszystkie
są obsłużone w bootstrapie):

- plugin Qt `xcb` (`qt6-qpa-plugins` / `qt6-qtbase-gui` / `qt6-base`) —
  bez niego Sunshine pada przy starcie traya;
- `org.kde.StatusNotifierWatcher` — repo dostarcza minimalny watcher
  (`scripts/streamhost-sni.py`, wymaga `python3-dbus`);
- Xvfb to software'owy framebuffer: capture X11 kopiuje klatki przez CPU,
  więc realne FPS przy 1080p bywają niższe niż w trybie Wayland/KMS.
  Input (XTest) działa niezależnie od tego.

## Audio w kontenerze (stereo + spatial 5.1/7.1)

Dźwięk nie wymaga `--device /dev/snd`: `streamhost-start.sh` (i sesja
Wayland) uruchamia stos PipeWire użytkownika sesji przez
`scripts/streamhost-audio.sh`, który wstępnie tworzy sinki Sunshine
`sink-sunshine-stereo`, `sink-sunshine-surround51`,
`sink-sunshine-surround71` (z jawnymi mapami kanałów — forma `5.1`/`7.1`
jest przez pipewire-pulse odrzucana). Klient Moonlight wybiera sink
zgodnie ze swoją konfiguracją audio (stereo/5.1/7.1). Weryfikacja:

```bash
docker exec -it streamhost bash -lc \
  'XDG_RUNTIME_DIR=/run/streamhost PULSE_SERVER=unix:/run/streamhost/pulse/native pactl list short sinks'
```

## Architektura a kontener

`--check` rozpoznaje profil `container` po `/.dockerenv`, `/run/.containerenv`
albo `cgroup` (docker/lxc/kubepods). Profil wpływa na:

- brak instalacji demona audio (nie ma gdzie go podłączyć),
- start/stop skryptami zamiast `systemctl`,
- ostrzeżenia o brakujących urządzeniach zamiast twardego `die`.
