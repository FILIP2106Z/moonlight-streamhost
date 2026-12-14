#!/usr/bin/env python3
"""Generator palety Material You (Monet) z tapety — bez zewnętrznych zależności.

Dlaczego własna implementacja, a nie matugen/wallust:
  * matugen to Rust — na Ubuntu LTS nie ma pakietu, trzeba by kompilować (wolno),
  * potrzebujemy czegoś, co działa identycznie na 5 dystrybucjach i w kontenerze,
  * paleta jest deterministyczna i testowalna (kontrasty liczone, nie „na oko").

Model koloru: OKLCH (perceptualnie równomierny). Tony Material (0-100) mapujemy
na jasność OKLCH — to przybliżenie HCT, ale zachowuje proporcje i kontrast.

Użycie:
  theme-material.py --wallpaper /sciezka/tapeta.jpg --mode dark --out /root/.config/streamhost-theme
  theme-material.py --seed "#6750A4" --mode light --out ./theme   # bez tapety
  theme-material.py --check      # self-test: paleta + kontrasty

Wyjście (w --out):
  colors.env        zmienne shell (PRIMARY=#..., ...)
  hypr-colors.conf  fragment hyprland.conf
  waybar.css        style paska
  gtk.css           kolory GTK3/GTK4
  wofi.css          style launchera
"""
from __future__ import annotations

import argparse
import math
import os
import shutil
import subprocess
import sys

# --- konwersje kolorów -------------------------------------------------------

def srgb_to_linear(c: float) -> float:
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4


def linear_to_srgb(c: float) -> float:
    c = max(0.0, min(1.0, c))
    return 12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055


def hex_to_rgb(h: str) -> tuple[float, float, float]:
    h = h.strip().lstrip("#")
    if len(h) == 3:
        h = "".join(ch * 2 for ch in h)
    return tuple(int(h[i:i + 2], 16) / 255.0 for i in (0, 2, 4))  # type: ignore[return-value]


def rgb_to_hex(rgb) -> str:
    return "#" + "".join(f"{round(max(0.0, min(1.0, c)) * 255):02X}" for c in rgb)


def rgb_to_oklch(rgb) -> tuple[float, float, float]:
    r, g, b = (srgb_to_linear(c) for c in rgb)
    l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
    m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
    s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
    l_, m_, s_ = (math.copysign(abs(v) ** (1 / 3), v) for v in (l, m, s))
    L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
    a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
    bb = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
    C = math.hypot(a, bb)
    H = math.degrees(math.atan2(bb, a)) % 360.0
    return L, C, H


def oklch_to_rgb(L: float, C: float, H: float):
    a = C * math.cos(math.radians(H))
    bb = C * math.sin(math.radians(H))
    l_ = L + 0.3963377774 * a + 0.2158037573 * bb
    m_ = L - 0.1055613458 * a - 0.0638541728 * bb
    s_ = L - 0.0894841775 * a - 1.2914855480 * bb
    l, m, s = l_ ** 3, m_ ** 3, s_ ** 3
    r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    b = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
    return tuple(linear_to_srgb(c) for c in (r, g, b))


def in_gamut(L: float, C: float, H: float, eps: float = 1e-4) -> bool:
    a = C * math.cos(math.radians(H))
    bb = C * math.sin(math.radians(H))
    l_ = L + 0.3963377774 * a + 0.2158037573 * bb
    m_ = L - 0.1055613458 * a - 0.0638541728 * bb
    s_ = L - 0.0894841775 * a - 1.2914855480 * bb
    l, m, s = l_ ** 3, m_ ** 3, s_ ** 3
    r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    b = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
    return all(-eps <= c <= 1 + eps for c in (r, g, b))


def tone_to_L(t: float) -> float:
    """Ton Material (0-100 = CIE L*) -> jasność OKLCH.

    Ton to L*, nie jasność liniowa: L*=6 to #111, a nie #010101. Dla szarości
    OKLab L = cbrt(Y), więc liczymy Y z L* i pierwiastkujemy.
    """
    t = max(0.0, min(100.0, t))
    y = ((t + 16.0) / 116.0) ** 3 if t > 8.0 else t / 903.296296296
    return y ** (1.0 / 3.0)


def tone(seed_lch, t: float, chroma_scale: float = 1.0, hue_shift: float = 0.0) -> str:
    """Kolor o zadanym tonie (0-100) z zachowaniem barwy nasiona."""
    _, C, H = seed_lch
    L = max(0.0, min(1.0, tone_to_L(t)))
    C = C * chroma_scale
    H = (H + hue_shift) % 360.0
    # zejdź z chromą, aż kolor wejdzie w gamut sRGB (bez przycinania kanałów)
    while C > 0.001 and not in_gamut(L, C, H):
        C *= 0.88
    return rgb_to_hex(oklch_to_rgb(L, C, H))


def luminance(hex_color: str) -> float:
    r, g, b = (srgb_to_linear(c) for c in hex_to_rgb(hex_color))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(a: str, b: str) -> float:
    la, lb = luminance(a), luminance(b)
    hi, lo = max(la, lb), min(la, lb)
    return (hi + 0.05) / (lo + 0.05)


# --- wyciąganie koloru z tapety ---------------------------------------------

def seed_from_wallpaper(path: str) -> str:
    """Najczęstszy 'kolorowy' piksel z 16x16 próbki (ffmpeg lub PIL)."""
    pixels: list[tuple[int, int, int]] = []
    if shutil.which("ffmpeg"):
        try:
            raw = subprocess.run(
                ["ffmpeg", "-v", "error", "-i", path, "-vf", "scale=16:16:flags=area",
                 "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                capture_output=True, timeout=30, check=True).stdout
            pixels = [tuple(raw[i:i + 3]) for i in range(0, len(raw) - 2, 3)]  # type: ignore
        except Exception:
            pixels = []
    if not pixels:
        try:
            from PIL import Image  # type: ignore
            im = Image.open(path).convert("RGB").resize((16, 16))
            pixels = list(im.getdata())
        except Exception:
            return "#6750A4"  # Material blue jako ostatnia deska ratunku

    buckets: dict[tuple[int, int, int], int] = {}
    for r, g, b in pixels:
        # kwantyzacja 32 poziomy — zgrubne klastrowanie bez zależności
        key = (r // 32 * 32, g // 32 * 32, b // 32 * 32)
        buckets[key] = buckets.get(key, 0) + 1
    def sat(key):
        mx, mn = max(key), min(key)
        return (mx - mn) / mx if mx else 0.0
    # preferuj kolorowe klastry; gdy tapeta jest szara — weź najczęstszy
    colorful = [(k, n) for k, n in buckets.items() if sat(k) > 0.12]
    pool = colorful or list(buckets.items())
    best = max(pool, key=lambda kv: kv[1] * (1.0 + sat(kv[0])))
    return rgb_to_hex(tuple(c / 255.0 for c in best[0]))


# --- paleta ------------------------------------------------------------------

def build_palette(seed_hex: str, dark: bool) -> dict[str, str]:
    s = rgb_to_oklch(hex_to_rgb(seed_hex))
    err = rgb_to_oklch(hex_to_rgb("#B3261E"))
    # neutralne: chroma mocno stłumiona, żeby tła nie były „kolorowe"
    p: dict[str, str] = {}
    if dark:
        p["primary"] = tone(s, 80)
        p["on_primary"] = tone(s, 20)
        p["primary_container"] = tone(s, 30)
        p["on_primary_container"] = tone(s, 90)
        p["secondary"] = tone(s, 80, 0.35)
        p["on_secondary"] = tone(s, 20, 0.35)
        p["secondary_container"] = tone(s, 30, 0.35)
        p["on_secondary_container"] = tone(s, 90, 0.35)
        p["tertiary"] = tone(s, 80, 0.45, 60)
        p["tertiary_container"] = tone(s, 30, 0.45, 60)
        p["on_tertiary_container"] = tone(s, 90, 0.45, 60)
        p["surface"] = tone(s, 6, 0.06)
        p["surface_container"] = tone(s, 12, 0.06)
        p["surface_container_high"] = tone(s, 18, 0.06)
        p["surface_variant"] = tone(s, 24, 0.06)
        p["on_surface"] = tone(s, 90, 0.04)
        p["on_surface_variant"] = tone(s, 75, 0.08)
        p["outline"] = tone(s, 60, 0.10)
        p["inverse_surface"] = tone(s, 90, 0.04)
        p["inverse_on_surface"] = tone(s, 15, 0.04)
        p["error"] = tone(err, 80)
        p["error_container"] = tone(err, 30)
        p["on_error_container"] = tone(err, 90)
    else:
        p["primary"] = tone(s, 40)
        p["on_primary"] = tone(s, 100)
        p["primary_container"] = tone(s, 90)
        p["on_primary_container"] = tone(s, 10)
        p["secondary"] = tone(s, 40, 0.35)
        p["on_secondary"] = tone(s, 100, 0.35)
        p["secondary_container"] = tone(s, 90, 0.35)
        p["on_secondary_container"] = tone(s, 10, 0.35)
        p["tertiary"] = tone(s, 40, 0.45, 60)
        p["tertiary_container"] = tone(s, 90, 0.45, 60)
        p["on_tertiary_container"] = tone(s, 10, 0.45, 60)
        p["surface"] = tone(s, 98, 0.06)
        p["surface_container"] = tone(s, 94, 0.06)
        p["surface_container_high"] = tone(s, 90, 0.06)
        p["surface_variant"] = tone(s, 85, 0.06)
        p["on_surface"] = tone(s, 10, 0.04)
        p["on_surface_variant"] = tone(s, 35, 0.08)
        p["outline"] = tone(s, 50, 0.10)
        p["inverse_surface"] = tone(s, 20, 0.04)
        p["inverse_on_surface"] = tone(s, 95, 0.04)
        p["error"] = tone(err, 40)
        p["error_container"] = tone(err, 90)
        p["on_error_container"] = tone(err, 10)

    # ANSI (foot, terminale) — Material-owe warianty zamiast domyślnych jaskrawych.
    # Barwy semantyczne mają STAŁE odcienie OKLCH (zielony ma być zielony niezależnie
    # od koloru nasiona); tylko jasność i chroma idą za paletą.
    base = 72 if dark else 38
    bright = 86 if dark else 55

    def hue(h: float, c: float = 0.13):
        return (0.7, c, h)

    ansi = [
        tone(s, 20 if dark else 30, 0.10),
        tone(hue(29, 0.16), base),
        tone(hue(145), base),
        tone(hue(105), base),
        tone(hue(264), base),
        tone(hue(330), base),
        tone(hue(195), base),
        tone(s, 85 if dark else 35, 0.04),
        tone(s, 40 if dark else 60, 0.10),
        tone(hue(29, 0.16), bright),
        tone(hue(145), bright),
        tone(hue(105), bright),
        tone(hue(264), bright),
        tone(hue(330), bright),
        tone(hue(195), bright),
        tone(s, 92 if dark else 20, 0.04),
    ]
    for i, c in enumerate(ansi):
        p[f"ansi{i}"] = c
    p["seed"] = seed_hex
    return p


def verify(p: dict[str, str]) -> list[str]:
    """Kontrasty, które muszą trzymać WCAG AA (4.5:1) dla tekstu."""
    checks = [
        ("on_surface", "surface"),
        ("on_surface_variant", "surface"),
        ("on_primary", "primary"),
        ("on_primary_container", "primary_container"),
        ("on_secondary_container", "secondary_container"),
        ("on_tertiary_container", "tertiary_container"),
        ("on_error_container", "error_container"),
    ]
    problems = []
    for fg, bg in checks:
        c = contrast(p[fg], p[bg])
        if c < 4.5:
            problems.append(f"{fg} na {bg}: {c:.2f}:1 (< 4.5)")
    return problems


# --- szablony ----------------------------------------------------------------

HYPR = """# Wygenerowane przez theme-material.py — NIE edytuj ręcznie
$primary           = rgb({primary})
$on_primary        = rgb({on_primary})
$primary_container = rgb({primary_container})
$surface           = rgb({surface})
$surface_container = rgb({surface_container})
$on_surface        = rgb({on_surface})
$outline           = rgb({outline})

general {{
    col.active_border    = rgb({primary}) rgb({tertiary}) 45deg
    col.inactive_border  = rgb({outline})
}}
decoration {{
    active_opacity   = 0.98
    inactive_opacity = 0.94
}}
"""

WAYBAR = """/* Wygenerowane przez theme-material.py */
window#waybar {{
    background: {surface};
    color: {on_surface};
    border-radius: 18px;
    border: 1px solid {outline};
}}
#workspaces button {{
    color: {on_surface_variant};
    border-radius: 14px;
    padding: 0 10px;
}}
#workspaces button.active {{
    background: {primary_container};
    color: {on_primary_container};
}}
#workspaces button.urgent {{
    background: {error_container};
    color: {on_error_container};
}}
#window, #tray {{
    background: {surface_container_high};
    border-radius: 14px;
    padding: 0 10px;
    margin: 0 2px;
}}
#clock, #battery, #network, #pulseaudio, #cpu, #memory, #backlight {{
    padding: 0 12px;
    margin: 0 2px;
    border-radius: 14px;
    background: {surface_container};
}}
tooltip {{
    background: {surface_container_high};
    border: 1px solid {outline};
    border-radius: 12px;
}}
tooltip label {{
    color: {on_surface};
}}
"""

GTK = """/* Wygenerowane przez theme-material.py */
@define-color accent_color {primary};
@define-color accent_bg_color {primary};
@define-color accent_fg_color {on_primary};
@define-color window_bg_color {surface};
@define-color window_fg_color {on_surface};
@define-color view_bg_color {surface_container};
@define-color headerbar_bg_color {surface_container};
@define-color headerbar_fg_color {on_surface};
@define-color card_bg_color {surface_container_high};
@define-color dialog_bg_color {surface_container_high};
@define-color borders {outline};
"""

WOFI = """/* Wygenerowane przez theme-material.py */
* {{
    font-family: "Inter", "Noto Sans", sans-serif;
    background: {surface};
    color: {on_surface};
}}
#window {{
    border: 1px solid {outline};
    border-radius: 18px;
}}
#entry {{
    background: {surface_container};
    color: {on_surface};
    border-radius: 14px;
    padding: 8px 12px;
}}
#entry:selected {{
    background: {primary_container};
    color: {on_primary_container};
}}
"""

SWAY = """# Wygenerowane przez theme-material.py — NIE edytuj ręcznie
set $bg          {surface}
set $surface     {surface_container}
set $container   {surface_container_high}
set $fg          {on_surface}
set $fg_dim      {on_surface_variant}
set $primary     {primary}
set $on_primary  {on_primary}
set $pc          {primary_container}
set $on_pc       {on_primary_container}
set $outline     {outline}
set $error       {error}
set $tertiary    {tertiary}
"""

FOOT = """# Wygenerowane przez theme-material.py
[main]
font={font}:size=11
pad=12x12
dpi-aware=no

[scrollback]
lines=10000

[cursor]
style=beam
beam-thickness=2

[colors]
alpha=0.97
foreground={on_surface}
background={surface}
selection-foreground={on_primary_container}
selection-background={primary_container}
cursor={primary}
regular0={ansi0}
regular1={ansi1}
regular2={ansi2}
regular3={ansi3}
regular4={ansi4}
regular5={ansi5}
regular6={ansi6}
regular7={ansi7}
bright0={ansi8}
bright1={ansi9}
bright2={ansi10}
bright3={ansi11}
bright4={ansi12}
bright5={ansi13}
bright6={ansi14}
bright7={ansi15}
"""


# --- tapeta --------------------------------------------------------------
# Czysty Python (zlib) — żadnego ImageMagick/ffmpeg, bo tego może nie być
# na świeżej maszynie. 1280x720 wystarcza: kompozytor skaluje ją do trybu.

def _chunk(tag: bytes, data: bytes) -> bytes:
    import struct
    import zlib
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def write_png(path: str, width: int, height: int, pixel) -> None:
    import struct
    import zlib
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filtr None
        ty = y / max(1, height - 1)
        for x in range(width):
            r, g, b = pixel(x / max(1, width - 1), ty)
            raw.append(round(max(0.0, min(1.0, r)) * 255))
            raw.append(round(max(0.0, min(1.0, g)) * 255))
            raw.append(round(max(0.0, min(1.0, b)) * 255))
    png = (b"\x89PNG\r\n\x1a\n"
           + _chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
           + _chunk(b"IDAT", zlib.compress(bytes(raw), 9))
           + _chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(png)


def make_wallpaper(path: str, p: dict[str, str], width: int = 1280, height: int = 720) -> None:
    """Gradient „Material You": cztery rogi palety + miękka poświata primary."""
    def rgb(c: str):
        return hex_to_rgb(c)

    c_tl, c_tr = rgb(p["surface"]), rgb(p["surface_container"])
    c_bl, c_br = rgb(p["primary_container"]), rgb(p["tertiary_container"])
    glow = rgb(p["primary"])
    gx, gy, gr = 0.72, 0.26, 0.55

    def mix(a, b, t):
        return (a[0] + (b[0] - a[0]) * t,
                a[1] + (b[1] - a[1]) * t,
                a[2] + (b[2] - a[2]) * t)

    def pixel(x: float, y: float):
        top = mix(c_tl, c_tr, x)
        bot = mix(c_bl, c_br, x)
        base = mix(top, bot, y * y * (3 - 2 * y))       # smoothstep
        d = math.hypot((x - gx) * 1.6, y - gy)         # lekko rozciągnięta
        a = max(0.0, 1.0 - d / gr) ** 2 * 0.32
        return mix(base, glow, a)

    write_png(path, width, height, pixel)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--wallpaper", help="tapeta, z której wyciągnąć kolor nasiona")
    ap.add_argument("--seed", help="kolor nasiona, np. #6750A4")
    ap.add_argument("--mode", choices=["dark", "light"], default="dark")
    ap.add_argument("--out", default=".")
    ap.add_argument("--make-wallpaper", metavar="PATH",
                    help="wygeneruj tapetę-gradient PNG z palety")
    ap.add_argument("--check", action="store_true", help="self-test palety")
    a = ap.parse_args()

    if a.check:
        seeds = ["#6750A4", "#E8DEF8", "#1B6B4A", "#B3261E", "#00658F", "#7D5260", "#808080"]
        bad = 0
        for s in seeds:
            for mode in ("dark", "light"):
                p = build_palette(s, mode == "dark")
                probs = verify(p)
                status = "ok" if not probs else "KONTRAST"
                if probs:
                    bad += 1
                print(f"{s} {mode:5s} primary={p['primary']} surface={p['surface']} "
                      f"on_surface={p['on_surface']} {status}")
                for pr in probs:
                    print(f"    ! {pr}")
        print(f"\nwynik: {len(seeds) * 2 - bad}/{len(seeds) * 2} palet spełnia WCAG AA dla tekstu")
        return 1 if bad else 0

    seed = a.seed or (seed_from_wallpaper(a.wallpaper) if a.wallpaper else "#6750A4")
    p = build_palette(seed, a.mode == "dark")
    problems = verify(p)

    os.makedirs(a.out, exist_ok=True)
    out = lambda n: os.path.join(a.out, n)  # noqa: E731
    with open(out("colors.env"), "w", encoding="utf-8") as f:
        f.write("# Wygenerowane przez theme-material.py\n")
        for k, v in p.items():
            f.write(f"{k.upper().replace('-', '_')}={v}\n")
    with open(out("hypr-colors.conf"), "w", encoding="utf-8") as f:
        # Hyprland przyjmuje rgb(RRGGBB), bez '#' — inaczej interpretuje kolor jako 0
        f.write(HYPR.format(**{k: v.lstrip("#") for k, v in p.items()}))
    with open(out("sway-colors.conf"), "w", encoding="utf-8") as f:
        f.write(SWAY.format(**p))
    with open(out("waybar.css"), "w", encoding="utf-8") as f:
        f.write(WAYBAR.format(**p))
    with open(out("gtk.css"), "w", encoding="utf-8") as f:
        f.write(GTK.format(**p))
    with open(out("wofi.css"), "w", encoding="utf-8") as f:
        f.write(WOFI.format(**p))

    # font: Inter gdy jest w systemie, inaczej monospace (foot sam znajdzie)
    font = "monospace"
    if shutil.which("fc-match"):
        try:
            fam = subprocess.run(["fc-match", "-f", "%{family}", "Inter"],
                                 capture_output=True, text=True, timeout=10).stdout
            if "Inter" in fam:
                font = "Inter"
        except Exception:
            pass
    with open(out("foot.ini"), "w", encoding="utf-8") as f:
        f.write(FOOT.format(font=font, **p))

    if a.make_wallpaper:
        try:
            make_wallpaper(a.make_wallpaper, p)
        except Exception as e:
            print(f"UWAGA: nie udało się wygenerować tapety: {e}", file=sys.stderr)

    print(f"seed    : {seed}  (tryb: {a.mode})")
    for k in ("primary", "primary_container", "surface", "on_surface", "outline", "tertiary"):
        print(f"  {k:18s} {p[k]}")
    if a.make_wallpaper:
        print(f"  tapeta            {a.make_wallpaper}")
    if problems:
        print("UWAGA: kontrast poniżej WCAG AA:", file=sys.stderr)
        for pr in problems:
            print("  " + pr, file=sys.stderr)
    print(f"zapisano w {a.out}/: colors.env hypr-colors.conf sway-colors.conf "
          f"waybar.css gtk.css wofi.css foot.ini")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
