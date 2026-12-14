# Instalacja krok po kroku

Cały host streamingu (Sunshine + Tailscale + pulpit) stawiasz **jedną linijką**.
Ta instrukcja prowadzi przez nią krok po kroku: co wpisać, co instalator
zrobi sam, co musisz kliknąć Ty i jak sprawdzić, że działa.

> Masz tylko 2 minuty? Wklej linijkę z kroku 1, pozwól jej pobrać pliki,
> a potem zrób kroki z sekcji „Po instalacji”. Reszta to szczegóły i pomoc
> przy problemach.

---

## 0. Zanim zaczniesz — wymagania

Checklista (wszystko musi się zgadzać):

- [ ] Masz **root** albo `sudo` na maszynie z GPU (VM, bare metal).
- [ ] System to **Ubuntu, Debian, Fedora, Arch lub openSUSE** (x86_64; ARM64 częściowo).
- [ ] Masz internet na tej maszynie (instalator pobiera pakiety i Sunshine).
- [ ] Na kliencie masz zainstalowane **Moonlight** i **Tailscale**
      (PC / Android / iOS).
- [ ] (Opcjonalnie) Klucz Tailscale `tskey-auth-...`, jeśli chcesz logowanie
      bez przeglądarki.

Niczego więcej nie musisz instalować ręcznie — pakiety, sterownik
i Sunshine dobierze skrypt sam.

## 1. Jedna linijka — instalacja

Wklej na maszynie z GPU:

```bash
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash
```

Co się stanie, krok po kroku:

1. Instalator pobiera `bootstrap.sh` i skrypty pomocnicze z GitHuba.
2. **Zapytanie 1 — OpenCode:** `Zainstalować OpenCode? [T/n]`.
   OpenCode to agent AI, który pomoże później przy błędach wymagających
   człowieka. Enter = „tak”, `n` = pomiń (streaming zadziała bez niego).
3. **Zapytanie 2 — GitHub (opcjonalne):**
   `Skonfigurować zgłaszanie błędów na GitHub? [t/N]`.
   Dzięki temu błędy da się jednym poleceniem wysłać jako issue z logami
   (sekcja „Zgłaszanie błędu”). Domyślnie odpowiedź to „nie” — nic nie musisz.
4. Właściwa instalacja: pakiety → sterownik GPU → Sunshine → dźwięk →
   Tailscale → start usług. Zwykle **5–10 minut**.
5. Jeśli instalator napisał **`ZRÓB REBOOT`** — zrestartuj maszynę
   (`sudo systemctl reboot`). Setup dokończy się sam po starcie.
   Uwaga: przy niestandardowych opcjach (np. `--fps 120`) po reboocie
   uruchom **tę samą linijkę jeszcze raz** — instalator jest idempotentny
   (bezpieczny przy ponownym uruchomieniu, nie psuje istniejącej konfiguracji).

### Warianty jednej linijki

```bash
# A) Domyślnie: headless Xorg (ścieżka sprawdzona, bez pulpitu)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash

# B) Z pulpitem Wayland (Hyprland albo sway) + motyw Material You
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto

# C) Wayland + 120 fps (tryb startowy; i tak dopasuje się do klienta)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto --fps 120 --resolution 1920x1080

# D) Bez agenta AI (żadnych pytań)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --no-opencode-prompt

# E) Bez instalacji sterownika GPU (sterownik już jest)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --skip-driver

# F) Z darmową grą testową Xonotic (szybki test obrazu i inputu)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --with-xonotic

# G) HDR (tylko Hyprland; gdy środowisko nie obsługuje — sam przejdzie na SDR)
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto --hdr
```

### Najpierw tylko podgląd planu (nic nie zmienia)

```bash
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/bootstrap.sh -o /tmp/bootstrap.sh
sudo bash /tmp/bootstrap.sh --check
```

`--check` wypisuje dystrybucję, GPU, wybrany pakiet Sunshine i **czego brakuje**
(np. `/dev/uinput` w kontenerze) — bez zmieniania systemu.

### Logowanie Tailscale bez przeglądarki

```bash
TS_AUTHKEY=tskey-auth-XXXXXX curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash
```

Bez klucza instalator tylko przypomni polecenie logowania (krok „Po instalacji”).

### Instalacja z pliku (gdy nie chcesz `curl | bash`)

```bash
curl -fsSLO https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh
sudo bash install.sh --desktop auto
```

---

## 2. Po instalacji — sprawdź, zaloguj, sparuj

Zrób te kroki w tej kolejności:

### Krok A: (tylko gdy instalator kazał) reboot

```bash
sudo systemctl reboot
```

### Krok B: zaloguj Tailscale (jeśli jeszcze tego nie zrobiłeś)

```bash
tailscale up --accept-dns=false --hostname gpu-stream
tailscale ip -4        # zapisz ten adres IP — to adres Twojego hosta
```

Otwórz link z polecenia `tailscale up` w przeglądarce i potwierdź logowanie.
Na kliencie zaloguj się do Tailscale **tym samym kontem**.

> Nigdy nie dodawaj `--advertise-exit-node` — to niepotrzebne i łamie AUP dostawców chmury.

### Krok C: pobierz repo (do parowania i diagnostyki)

```bash
sudo git clone https://github.com/FILIP2106Z/moonlight-streamhost.git ~/moonlight-streamhost
cd ~/moonlight-streamhost
```

### Krok D: sparuj Moonlight z hostem

1. W Moonlight na kliencie: **Add PC** → wpisz IP z kroku B
   (`tailscale ip -4`). Moonlight pokaże **PIN** (np. `1234`).
2. Na hoście zamienisz PIN na parę — `1234` zastąp swoim PIN-em:

```bash
./scripts/pair-client.sh 1234 moj-klient
```

3. W Moonlight powinien pojawić się host z aplikacjami
   **Desktop / Terminal / Xonotic / Steam Big Picture**.

### Krok E: pierwszy test (2 minuty)

1. Uruchom w Moonlight wpis **Desktop**.
2. Ustaw w Moonlight rozdzielczość i FPS (np. 1920×1080, 60 lub 120).
   Resztą (tryb wyjścia) zajmie się `stream-mode.sh` automatycznie.
3. **Sprawdź input:** rusz myszą (kursor ma się poruszać) i wpisz coś
   z klawiatury (np. otwórz Terminal: `Ctrl+Alt+T` / wpis Terminal).
4. Jeśli działa — gotowe. Jeśli obraz jest, a input nie — sekcja
   „Mysz/klawiatura nie działa” niżej.

### Krok F: szybka diagnostyka (opcjonalnie, zawsze, gdy coś nie gra)

```bash
./scripts/verify.sh
```

Pokazuje usługi, GPU, porty Sunshine, Tailscale, enkoder (NVENC/VAAPI)
i robi 5-sekundowy test kodowania.

### Web UI Sunshine

Adres: `https://<tailscale-ip>:47990` — użytkownik `admin`, hasło instalator
wydrukował na końcu instalacji. Identyczna kopia leży w pliku
`/root/.sunshine_webui_pass` (albo `/home/streamhost/.sunshine_webui_pass`
dla pulpitu Wayland), uprawnienia `600`.

---

## 3. Mysz / klawiatura nie działa (obraz jest)

Najpierw uruchom ponownie tę samą instalację (jest idempotentna) —
w większości przypadków to wystarcza. Jeśli dalej nie działa:

1. **Zobacz, co mówi sesja** (Wayland):

   ```bash
   grep input /run/streamhost/session.log | tail -10
   ```

   Komunikat `input: /dev/uinput dostępny` = OK. Brak dostępu = punkt 2.
   Linia `input: seatd obecny` = kompozytor ma szansę czytać urządzenia;
   w logu szukaj też `backend libinput niedostępny` (wtedy obraz działa,
   input nie — punkt 3).

2. **Sprawdź urządzenie i uprawnienia:**

   ```bash
   ls -l /dev/uinput                 # ma być: crw-rw---- root input
   id streamhost                     # grupy mają zawierać m.in. „input”
   systemctl is-active streamhost-compositor sunshine   # obie: active
   ls /dev/input/by-id/ | grep -i sunshine   # urządzenia utworzone przez Sunshine
   ```

   Brak `/dev/uinput` → `sudo modprobe uinput`.
   Brak grupy `input` → instalator dodaje ją przy instalacji; po ręcznej
   poprawie zrestartuj usługi: `sudo systemctl restart streamhost-compositor sunshine`.
   Pusta lista `by-id` = Sunshine nie może otworzyć `/dev/uinput`
   (reguły udev — ponowna instalacja je naprawia).

3. **Kompozytor nie widzi urządzeń** (są w `/dev/input`, ale mysz/klawiatura
   martwe): sprawdź seatd — bez niego sway/Hyprland nie uruchomią backendu
   libinput (sam `headless` urządzeń nie tworzy):

   ```bash
   systemctl is-active streamhost-seatd    # musi być: active
   ls -l /run/seatd.sock
   ./scripts/verify.sh                     # sekcja Input: sway get_inputs / hyprctl devices
   ```

   Naprawa: `sudo systemctl enable --now streamhost-seatd.service` i restart
   kompozytora (albo po prostu ponowna instalacja z `--desktop auto`).

4. **Kontener Docker:** samo `--device /dev/uinput` nie wystarczy —
   kompozytor potrzebuje też urządzeń wejścia. Odtwórz kontener z:

   ```bash
   --device /dev/uinput --device /dev/input
   ```

   (pełny przykład: [docs/CONTAINER.md](CONTAINER.md)). Uwaga: w kontenerze
   aktywacja seatd zwykle wymaga VT, którego kontener nie ma — input
   w trybie Wayland w Dockerze może mimo to nie działać (ścieżka Xorg działa).

5. Szczegóły per kompozytor: [docs/DESKTOP.md](DESKTOP.md#troubleshooting).

## 4. Czarny ekran / brak hosta w Moonlight

1. Uruchom `./scripts/verify.sh` (krok F wyżej) — powie, która usługa padła.
2. Sprawdź właściwą sekcję w [docs/TROUBLESHOOTING.md](TROUBLESHOOTING.md):
   czarny ekran, brak dźwięku, software encoder (libx264), brak hosta,
   rozdzielczość.
3. Logi na miejscu zdarzenia:
   - instalacja: `/var/log/streamhost-bootstrap.log`
   - sesja Wayland: `/run/streamhost/session.log`
   - Xorg: `/var/log/Xorg.0.log`
   - Sunshine: `~/.config/sunshine/sunshine.log` (użytkownik `streamhost`
     dla Waylanda, `root` dla Xorga)

## 5. Zgłaszanie błędu — trzy sposoby

Wybierz dowolny; najszybciej jest sposób B.

### A) Ręcznie na GitHubie

Repo: **https://github.com/FILIP2106Z/moonlight-streamhost/issues** —
„New issue”, wklej wynik `./scripts/verify.sh` i fragment logu (sekcja 4).

### B) Automatycznie jednym poleceniem (polecane)

Z katalogu repo na hoście:

```bash
./scripts/ai-issue.sh \
  --title "Opis problemu w jednym zdaniu" \
  --log /var/log/streamhost-bootstrap.log \
  --log /run/streamhost/session.log \
  --label bug
```

Skrypt sam dołącza informacje o środowisku (OS, GPU nie — wyniki `verify.sh`
i ostatnie linie logów) i tworzy issue. Działa przez `gh` CLI
lub token z pliku `/root/.config/streamhost/github_token` (patrz
[AGENTS.md](../AGENTS.md), sekcja dostępu do GitHuba).
**Nigdy nie wklejaj tokenu do issue ani do commita.**

Na instalacji z pulpitem Wayland ten sam skrypt masz też jako
`/usr/local/bin/ai-issue.sh`.

### C) Przez agenta AI (OpenCode), gdy problem wymaga człowieka

```bash
opencode auth login   # jednorazowo (albo ustaw ANTHROPIC_API_KEY / OPENAI_API_KEY)
cd ~/moonlight-streamhost
opencode
```

i poproś np.: *„nie działa mysz w Moonlight, obraz jest — zdiagnozuj
i napraw”*. Agent ma zielone światło do czytania logów z sekcji 4
i zerknij do [AGENTS.md](../AGENTS.md) po zasady pracy w tym repo.

## 6. Aktualizacja / naprawa — uruchom instalację jeszcze raz

```bash
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/install.sh | sudo bash -s -- --desktop auto
```

Instalator pobiera zawsze najnowszą wersję z `main` i jest **idempotentny**:
nie nadpisuje Twoich aplikacji Sunshine ani działającej konfiguracji.
Te same opcje co przy pierwszej instalacji.

## 7. Wyłączenie hosta (bez odinstalowywania)

```bash
sudo systemctl disable --now sunshine streamhost-compositor xorg-headless openbox pulseaudio-system
```

W kontenerze bez systemd: `/usr/local/bin/streamhost-stop.sh`.
Pliki konfiguracyjne (`/etc/streamhost`, `/etc/X11/xorg.conf`, configi
Sunshine) zostają — ponowna instalacja je zachowa.

---

## Powiązane dokumenty

| Dokument | Kiedy otworzyć |
|---|---|
| [docs/DESKTOP.md](DESKTOP.md) | Pulpit Wayland: Hyprland/sway, Material You, HDR, input |
| [docs/CONTAINER.md](CONTAINER.md) | Docker/LXC: wymagane urządzenia i przykład uruchomienia |
| [docs/TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Czarny ekran, dźwięk, libx264, brak hosta |
| [AGENTS.md](../AGENTS.md) | Token GitHub (device flow) i zasady commitów dla agentów AI |
