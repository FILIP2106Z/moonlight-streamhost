# Troubleshooting

## Moonlight w ogóle się nie łączy (host offline / odrzuca połączenie)

Host jest w Moonlight widoczny (albo wyskakuje błąd połączenia), ale po
kliknięciu aplikacji nic się nie dzieje. Kolejność sprawdzania:

```bash
./scripts/verify.sh
```

1. **Kompozytor działa?** Sekcja „Wayland” w verify nie może pokazywać
   „brak session.env”. Bez kompozytora Sunshine słucha na portach, ale
   sesji streamingu nie otworzy (w logu Sunshine: powtarzające się
   błędy prep-cmd `stream-mode.sh`).

   ```bash
   # systemd (VM/bare metal):
   sudo systemctl restart streamhost-compositor sunshine
   # kontener (bez systemd):
   /usr/local/bin/streamhost-stop.sh && /usr/local/bin/streamhost-start.sh
   ```

2. **Świeże środowisko Sunshine:** po restarcie kompozytora Sunshine MUSI
   wystartować na nowo (czyta `session.env`). Na systemd robi to
   `PartOf=streamhost-compositor.service`; ręcznie zawsze restartuj **obie**
   usługi tym samym poleceniem (jak wyżej), nie tylko compositor.

3. **Inna tożsamość hosta:** zmiana trybu Xorg↔Wayland zmienia użytkownika
   Sunshine (root↔streamhost) i jego certyfikaty — Moonlight trzyma starą
   tożsamość i połączenie jest odrzucane. Naprawa: usuń hosta w Moonlight,
   **Add PC** tym samym adresem IP (Tailscale), sparuj od nowa
   (`scripts/pair-client.sh <PIN> <nazwa>`).

4. **Porty i adres:** `ss -tlnp | grep 4798` — muszą słuchać 47984/47989/47990.
   Moonlight musi łączyć się adresem z `tailscale ip -4` na hoście
   (klient zalogowany do tego samego tailnetu), nie adresem LAN spoza sieci.

Szczegóły logów: `~/.config/sunshine/sunshine.log` (użytkownik `streamhost`
albo root), `/run/streamhost/session.log`, `/var/log/Xorg.0.log`.

## Brak obrazu / czarny ekran w Moonlight

```bash
systemctl status xorg-headless
DISPLAY=:0 xdpyinfo | head -5
tail -40 /var/log/Xorg.0.log
```

- `(EE) No devices detected` → zły `BusID` w `/etc/X11/xorg.conf`. Sprawdź:
  `nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader` → np. `00000000:00:06.0` = `PCI:0:6:0`.
- `(WW) NVIDIA: No matching Device section` → sterownik `nvidia` nie wskazuje karty.
- Ekran 8x8 → `xrandr --fb 1920x1080` albo wymuś tryb:
  `DISPLAY=:0 xrandr --output DP-0 --mode 1920x1080`.

## Jest obraz, nie ma dźwięku

```bash
systemctl status pulseaudio-system
PULSE_SERVER=unix:/run/pulse/native pactl info | grep -E 'Default Sink|Default Source'
PULSE_SERVER=unix:/run/pulse/native pactl list short sources
```

Oczekiwane: `Default Sink: virtual_speaker`, źródło `virtual_speaker.monitor`.
Test: `PULSE_SERVER=unix:/run/pulse/native speaker-test -c2 -t sine -l1`.

W Sunshine log musi być brak `Couldn't connect to pulseaudio`. Jeśli jest — usługa Sunshine
nie ma `PULSE_SERVER` (patrz `/etc/systemd/system/sunshine.service`).

## Sunshine używa libx264 (software) zamiast NVENC

W logu: `Found H.264 encoder: libx264 [software]`.

To prawie zawsze niezgodność CUDA: Sunshine zbudowany pod CUDA 13 na sterowniku < 580.

```bash
nvidia-smi --query-gpu=driver_version --format=csv,noheader   # np. 570.195.03
sunshine --version
```

Rozwiązanie A: wersja Sunshine dopasowana do sterownika (`2025.122.141614` dla CUDA 12).
Rozwiązanie B: nowszy sterownik (`nvidia-driver-590`) i restart VM.

## Input nie działa (klawiatura/pad)

```bash
ls -l /dev/uinput          # musi być crw-rw---- root input, MODE 0660
getent group input
udevadm control --reload-rules && udevadm trigger
lsmod | grep uinput
```

Brak urządzenia → `modprobe uinput` + `echo uinput > /etc/modules-load.d/uinput.conf`.

### Input nie działa w trybie Wayland (obraz jest, mysz/klawiatura martwe)

Na Xorgu działało, a na Waylandzie nie? To prawie zawsze jedna z trzech warstw:

1. **Sunshine nie może utworzyć wirtualnych urządzeń** (brak dostępu do
   `/dev/uinput` dla użytkownika `streamhost`):

   ```bash
   ls -l /dev/uinput        # crw-rw---- root input
   id streamhost            # grupy muszą zawierać „input”
   ls /dev/input/by-id/ | grep -i sunshine   # puste = Sunshine nie utworzył urządzeń
   ```

   Naprawa: `udevadm control --reload-rules && udevadm trigger`, potem
   `systemctl restart sunshine`. Bootstrap od wersji z seatd instaluje
   własną regułę `60-uinput-streaming.rules` i ustawia grupę/tryb wprost —
   ponowne uruchomienie instalacji to naprawia.

2. **Kompozytor nie ma backendu libinput** (sam `headless` urządzeń nie tworzy):

   ```bash
   systemctl is-active streamhost-seatd     # musi być active
   ls -l /run/seatd.sock
   grep input: /run/streamhost/session.log | tail -5
   ```

   Naprawa: `sudo systemctl enable --now streamhost-seatd.service streamhost-compositor.service`
   (albo ponownie: instalator z `--desktop auto`). Gdyby libinput nie wstał,
   sesja loguje `backend libinput niedostępny — ponawiam samym headless`
   i obraz działa dalej bez inputu.

3. **Kompozytor nie widzi urządzeń Sunshine** — zweryfikuj jednym poleceniem:
   `./scripts/verify.sh` (sekcja „Input”): urządzenia w `/dev/input/by-id`,
   ale pusta lista `sway get_inputs` / `hyprctl devices` = problem warstwy 2.

## Klient nie widzi hosta w Moonlight

```bash
tailscale status
tailscale ip -4
tailscale ping <ip-klienta>
ss -tlnp | grep -E '4798|4799'
```

- `via DERP` = ruch przez relay → +150–250 ms. Hole punching nie wyszedł
  (symetryczny NAT). Spróbuj: `tailscale netcheck`, inne sieci, albo zaakceptuj DERP.
- Brak portów 47984/47989/47990 → `systemctl restart sunshine`, sprawdź `origin_web_ui_allowed = wan`.

## Rozdzielczość nie zmienia się na 1080p

```bash
DISPLAY=:0 xrandr | head -5
```

Sunshine zmienia tryb przez `xrandr` na złączu wykrytym w `apps.json` (`DP-0` na NVIDIA).
Jeśli złącze ma inną nazwę (`HDMI-1`, `DP-1`), popraw `prep-cmd` w
`/root/.config/sunshine/apps.json`.

## „cudaErrorInsufficientDriver”

Patrz sekcja wyżej. To nie jest błąd karty — to wersja runtime CUDA w Sunshine.

## Po restarcie VM nic nie działa

```bash
systemctl --failed
journalctl -u xorg-headless -u sunshine -n 50 --no-pager
```

Usługi są `enabled`. Jeśli Tailscale wymaga ponownego logowania (`NeedsLogin`):
`tailscale up --accept-dns=false --hostname <nazwa>`.

## Jak zebrać diagnostykę do zgłoszenia

```bash
bash scripts/verify.sh
```
