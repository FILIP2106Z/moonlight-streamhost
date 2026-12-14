# Pomiary — RTX A4000, VM w Oslo (gpu.ai, region „eu-west")

Wszystkie liczby zmierzone na maszynie, nie oszacowane. Data: 2026-12-13/14.

## Sprzęt

| Element | Wartość | Komenda |
|---|---|---|
| GPU | NVIDIA RTX A4000, 16 GB (15352 MiB), Ampere GA104 | `nvidia-smi` |
| Sterownik / CUDA | 570.195.03 / 12.8 (open kernel modules) | `nvidia-smi` |
| CPU | 4 vCPU AMD EPYC 7452 @ 2.0 GHz | `nproc`, `lscpu` |
| RAM | 20 GiB | `free -h` |
| Dysk | 96 GB | `df -h /` |
| Wirtualizacja | KVM | `systemd-detect-virt` |

## Lokalizacja: Oslo, nie Frankfurt

```
$ curl -s https://www.cloudflare.com/cdn-cgi/trace | grep -E 'colo|loc'
colo=OSL
loc=NO
```

Potwierdzenie RTT TCP do miast (mediana z 9–15 prób `socket.connect`):

| Cel | Mediana |
|---|---|
| Oslo (uio.no) | 7.1 ms |
| Kopenhaga | 16.0 ms |
| Warszawa | 32.2 ms |
| Frankfurt | 33.9 ms |
| Wrocław (pwr.edu.pl) | 42.3 ms |

## RTT do Wrocławia

NTP/UDP (`scripts/measure-rtt.py`, 30–40 próbek):

| Cel | min | med | avg | max | jitter |
|---|---|---|---|---|---|
| Wrocław (OVH) | 38.6 | 50.7 | 47.2 | 53.0 | 6.1 ms |
| Warszawa | 46.8 | 49.4 | 50.3 | 82.6 | 3.0 ms |

TCP handshake (15 próbek):

| Cel | min | med | max |
|---|---|---|---|
| pwr.edu.pl | 40.4 | 41.9 | 59.9 |
| uwr.edu.pl | 41.6 | 43.0 | 126.9 |
| wp.pl | 31.8 | 32.0 | 49.2 |

Wniosek: brak trasy bezpośredniej do Wrocławia — ruch idzie przez Oslo, ~10 ms dalej niż Warszawa.
Dla 1080p60 nadal grywalne (~50 ms end-to-end), ale to nie „LAN-like”.

## Przepustowość

| Test | Wynik |
|---|---|
| Upload (`speed.cloudflare.com/__up`, 50 MB) | 43.2 MB/s = 346 Mbps |
| Download (Hetzner 100 MB) | 26.1 MB/s = 208 Mbps |
| Download (dl.xonotic.org, 1.2 GB) | 101 MB/s = 808 Mbps |

## NVENC

| Test | Wynik |
|---|---|
| 600 klatek 1080p60, `h264_nvenc -b:v 20M` | 9.98 s = 2.66× realtime, 160 fps |
| Benchmark 20 s, preset p4 | `rtime=3.171 s` = 6.3× realtime (~378 fps) |
| Pobór mocy podczas kodowania | 56 W (idle 14 W) |
| VRAM podczas kodowania | 218–448 MiB |

`nvidia-smi` **nie raportuje** licznika NVENC na tej VM (`Encoder Stats: Active Sessions 0`,
`utilization.encoder 0%`) — ograniczenie wirtualizacji. Dowodem jest przepustowość kodowania,
pobór mocy i działający strumień.

## VRAM — test do maksimum

```
start: free 14758 MiB / total 14966 MiB
allocated 28 x 512 MiB  → free 422 MiB (OutOfMemory przy 29. bloku)
nvidia-smi: 14547 MiB / 15352 MiB = 95 %
po zwolnieniu: 45 MiB
```

Pełne 16 GB dostępne, alokacja/zwolnienie bez błędów.

## Benchmark z ray tracingiem (GravityMark 1.89, Vulkan RT)

Test: 200 000 asteroid, temporal AA, Vulkan ray tracing na rdzeniach RT (Ampere GA104).
Próbkowanie `nvidia-smi` co 1 s w trakcie każdego przebiegu.

| Test | Score | FPS | GPU util | Moc | SM clock | Temp | VRAM |
|---|---|---|---|---|---|---|---|
| **1080p RT** (1920×1080) | **25 732** | **154.1** | 100 % | 140 W | 1830 MHz | 73 °C | 2720 MiB |
| **4K RT** (3840×2160, okno) | **14 298** | **85.6** | 100 % | 140 W | 1875 MHz | 82 °C | 3451 MiB |
| 1080p raster (bez RT) | 29 566 | 177.0 | 99 % | 140 W | – | 82 °C | – |

Wnioski:

- Karta jest **limitowana mocą (140 W TDP)**, nie temperaturą — to znaczy, że jest wyciśnięta do końca;
  dalsze „podkręcanie” nie da FPS-ów, bo i tak dobija do power limitu.
- Koszt ray tracingu przy 1080p: 154.1 vs 177.0 FPS = **-13 %** (rdzenie RT 2. generacji radzą sobie z 200k asteroid).
- 4K RT: 85.6 FPS na A4000 — czyli 4K/60 w grach z RT jest w zasięgu, o ile gra nie jest cięższa od GravityMarka.
- VRAM rośnie z 2.7 GB (1080p) do 3.5 GB (4K) — 16 GB daje duży zapas.

Odtworzenie:

```bash
sudo ./scripts/install-gravitymark.sh          # ~190 MB, EULA (darmowe do użytku prywatnego)
# albo: sudo bash bootstrap.sh --with-benchmarks
cd /opt/gravitymark
./run_fullscreen_vk_rt.sh -width 1920 -height 1080 -benchmark 1 -close 1 -count 1   # 1080p RT
./run_windowed_vk_rt.sh   -width 3840 -height 2160 -benchmark 1 -close 1 -count 1   # 4K RT
./run_fullscreen_vk.sh    -width 1920 -height 1080 -benchmark 1 -close 1 -count 1   # raster
```

Uwaga: `nvidia-smi` w tej VM nie pokazuje licznika NVENC ani obciążenia rdzeni RT
(`utilization.gpu` pokazuje 100 %, ale `Encoder Stats` = 0) — to ograniczenie wirtualizacji.

## Moonlight end-to-end

| Element | Wynik |
|---|---|
| Parowanie | OK (PIN przez `/api/pin`) |
| Strumień | 1920×1080, HEVC NVENC |
| FPS | stałe 60 |
| Opóźnienie (odczyt klienta) | **~50 ms** |
| Tailscale do klienta | 51 ms, **DIRECT** (hole punching) |
| Audio | wirtualny sink, potwierdzone odsłuchem |
| Gra testowa | Xonotic (darmowa), 1080p60 |

### Metoda pomiaru latencji

- RTT sieci: `tailscale ping <klient>` (ICMP-like przez tailnet) oraz TCP handshake do hostów PL.
- End-to-end: overlay Moonlight (Ctrl+Alt+Shift+S) — „network latency” + „host processing”,
  odczyt podczas gry.
- Brak pomiaru glass-to-glass kamerą (host headless, brak fizycznego monitora do porównania zegarów).

## Koszt

~0.95 h × $0.145/h ≈ $0.13 (VM rozliczana godzinowo, brak stop/start — tylko terminate).
