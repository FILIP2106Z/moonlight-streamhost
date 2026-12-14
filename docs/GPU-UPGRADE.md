# Większe GPU pod 4K z RT/PT (analiza przed zakupem)

Ceny: **gpu.ai/pricing, odczyt 2026-12-14** (live, per sekunda). Specyfikacje: NVIDIA / Wikipedia
„List of Nvidia GPUs" (wiersze L40/L40S zweryfikowane). Wydajność w CP2077: OpenBenchmarking
(profil „Cyberpunk 2077", Proton/Linux) + raport użytkownika 5090 z wątku OptiScaler.

## Dlaczego A4000 przestała wystarczać

A4000 = pełny GA104 (to samo co RTX 3070 Ti) przycięty do **140 W**. W GravityMarku 1080p RT
dawała 154 FPS przy 100% util i dokładnie 140 W — czyli do końca swojego power limitu.
Do 4K z path tracingiem brakuje przede wszystkim **przepustowości pamięci i rdzeni RT 3./4. generacji**,
nie VRAM (16 GB wystarcza).

## Porównanie (gpu.ai, 2026-12-14)

| GPU | VRAM | BW | TGP | CUDA | RT cores | Cena community | Cena dedykowana | FP32 |
|---|---|---|---|---|---|---|---|---|
| RTX A4000 (obecna) | 16 GB | 448 GB/s | 140 W | 6144 | 48 (2 gen) | $0.10/h | – | 22.5 TFLOPS |
| **RTX 4090** | 24 GB | 1008 GB/s | 450 W | 16384 | 128 (3 gen) | **$0.39/h** | $1.02/h | 82.6 |
| **RTX 5090** | 32 GB | 1792 GB/s | 575 W | 21760 | 170 (4 gen) | **$0.56/h** | $1.60/h | 104.8 |
| L40S | 48 GB | 864 GB/s | 350 W | 18176 | 142 (3 gen) | $0.85/h | $1.01/h | 91.6 |
| RTX PRO 5000 (Blackwell) | 48 GB | 1344 GB/s | 300 W | 14080 | – | $0.65/h | – | – |

### Werdykt

- **L40S nie jest kartą do gier.** To serwerowy AD102 z **limitem 350 W** (4090 ma 450 W),
  bez wyjść obrazu i z 48 GB, których CP2077 nie użyje (4K PT zjada ~13–15 GB).
  Płacisz **2.2× więcej niż za 4090** za VRAM, którego gra nie dotknie.
- **5090 to najlepszy wybór pod PT**, mimo wyższej stawki: rdzenie RT 4. gen. + 1792 GB/s
  dają realnie ~1.5× 4090 w path tracingu. Przy $0.56/h to nadal ~0.35× ceny L40S na FPS.
- **4090 to najlepszy stosunek FPS/$** ($0.39/h) i wystarcza na 4K PT z DLSS + FG.
- **RTX PRO 5000 48 GB** ($0.65) ma sens tylko, gdy potrzebujesz VRAM do AI — do gier jest wolniejszy od 4090.

## Ile godzin za pozostały budżet (~$4.8)

| GPU | $/h | Godziny | Co zdążysz |
|---|---|---|---|
| 4090 community | 0.39 | ~12 | setup 1 h + CP2077 (75 GB) + testy + granie |
| 5090 community | 0.56 | ~8.5 | setup 1 h + CP2077 + testy, mniej zapasu |
| L40S community | 0.85 | ~5.6 | setup + jeden test, zero grania |

Do tego dochodzi **koszt gry** (GOG/Steam ~€60) — poza budżetem gpu.ai.

## Cyberpunk 2077, 4K, path tracing — realia

Dane, na których się opieram:

- OpenBenchmarking, CP2077 **4K Ultra (raster)** pod Protonem: **RTX 4090 ≈ 116 FPS** (10 wyników).
  To potwierdza, że 4090 w 4K raster jest ~4× szybsza od A4000 (A4000 w 1080p raster miała 177 FPS).
- Raport użytkownika **RTX 5090 na Linuksie**, CP2077 2.31, **PT + Ray Reconstruction**,
  DLSS Auto (render 1920×1080 → 4K): **89.5 FPS bez NR, 70.7 FPS z NR** (mediana z ~2 min rozgrywki).

Szacunek (ekstrapolacja z powyższych, **nie pomiar**):

| Karta | 4K PT, DLSS Performance | 4K PT + RR + Frame Gen |
|---|---|---|
| 4090 | ~40–50 FPS | ~65–80 FPS (po odjęciu narzutu vkd3d) |
| 5090 | ~55–70 FPS | ~70–90 FPS (raport wyżej) |

### Pułapki Linuksa, które zjedzą wieczór

1. **Frame Generation wymaga podmiany DLL Streamline.** CP2077 ładuje własne `sl.*.dll`;
   na Linuksie FG działa, ale z artefacts/timingami, dopóki nie wrzucisz nowszego
   [Streamline SDK](https://github.com/NVIDIA-RTX/Streamline/releases) do `bin/x64`.
   Nie używaj `PROTON_DLSS_UPGRADE=1` — w CP2077 psuje to FG.
2. **vkd3d-proton kosztuje ~10–20%** względem Windows przy RT/PT (DXR → Vulkan RT).
   Na kartach z małym zapasem (4070) PT na Linuksie potrafi utknąć na ~40 FPS.
3. **HDR nie działa na X11.** Sunshine + Xorg = SDR. HDR wymaga gsrs/gamescope + KMS,
   czyli innej konfiguracji niż ta w `bootstrap.sh`.
4. **CPU ma znaczenie.** CP2077 w 4K PT jest nadal wrażliwy na CPU (symulacja, draw call).
   4 vCPU z tej VM to za mało; na hoście z 4090/5090 sprawdź `nproc` — powinno być ≥8.
5. **Dysk.** Gra ~75 GB + prefix Protona + system → **96 GB to za mało**. Bierz instancję
   ze 150–200 GB albo montuj dodatkowy wolumen.

## Checklist przed startem nowej instancji

```bash
# 1. po SSH, zanim cokolwiek zainstalujesz
nproc; free -g | head -2; df -h /; nvidia-smi --query-gpu=name,memory.total,power.limit --format=csv
# 2. czy region jest blisko Wrocławia (cel: < 45 ms mediany)
python3 scripts/measure-rtt.py pwr.edu.pl
# 3. upload — 4K60 HEVC to 40–60 Mbps, potrzeba zapasu
curl -s -o /dev/null -w '%{speed_upload}\n' -F file=@/dev/zero https://speed.hetzner.de/ 2>/dev/null || \
  curl -s -o /dev/null -w '%{speed_upload}\n' -T <(head -c 200M /dev/zero) https://speed.hetzner.de/upload
```

Potem standardowo:

```bash
curl -fsSL https://raw.githubusercontent.com/FILIP2106Z/moonlight-streamhost/main/bootstrap.sh -o /root/bootstrap.sh
sudo TS_AUTHKEY=tskey-auth-... bash /root/bootstrap.sh
```

`bootstrap.sh` sam dobierze sterownik i wersję Sunshine. **Uwaga na 5090/Blackwell:**
wymaga drivera ≥ 570; jeśli obraz VM ma starszy, skrypt go doinstaluje i wznowi się po reboocie.
Przy driverze ≥ 580 wchodzi najnowszy Sunshine (NVENC AV1) — bez pułapki CUDA 13 z A4000.

## CP2077 bez Steama (GOG)

Gra z GOG nie wymaga Steama: pobierz instalator/plik z biblioteki GOG, uruchom przez
Heroic Games Launcher albo ręcznie przez Proton:

```bash
# Heroic (AppImage) — najprościej, ma własny prefix i autoinstalację
wget -O Heroic.AppImage https://github.com/Heroic-Games-Launcher/HeroicGamesLauncher/releases/latest/download/Heroic.AppImage
chmod +x Heroic.AppImage
DISPLAY=:0 ./Heroic.AppImage
```

Benchmark w grze ma tryb `-benchmark` (wynik w `summary.json`), więc da się to zmierzyć
liczbowo, tak jak GravityMark.

## Czego unikać

- **Instancje „community"** na gpu.ai są na współdzielonym hoście — deklarowana specyfikacja
  bywa niższa (mniej vCPU, gorszy upload, noisy neighbor). Zmierz po starcie, nie zakładaj.
- **Regionów daleko od Polski.** Oslo dawało 42–51 ms; region US to 150–250 ms i streaming
  przestaje być grywalny niezależnie od GPU.
- **L40S „bo 48 GB"** — do gier to przepłacenie; 48 GB przydaje się do LLM-ów, nie do CP2077.
