#!/usr/bin/env python3
"""Pomiar RTT/jitter przez UDP-NTP (ICMP bywa blokowany przez seccomp w VM).

Użycie:  python3 measure-rtt.py [ip ...]
Domyślnie: Wrocław OVH, Warszawa, Oslo, Frankfurt.
"""
import socket, statistics, sys, time

DEFAULT = [
    ("Wroclaw (OVH)", "51.38.131.245"),
    ("Warszawa", "194.146.251.100"),
    ("Oslo (uio.no)", "129.240.2.6"),
    ("Frankfurt (hetzner)", "88.198.248.254"),
]


def ntp_rtt(ip: str, n: int = 30) -> list[float]:
    out = []
    for _ in range(n):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(1.2)
        t0 = time.perf_counter()
        try:
            s.sendto(b"\x1b" + 47 * b"\0", (ip, 123))  # NTP client, 48 B
            s.recvfrom(48)
            out.append((time.perf_counter() - t0) * 1000)
        except OSError:
            pass
        finally:
            s.close()
        time.sleep(0.04)
    return out


def main() -> int:
    targets = [(a, b) for a, b in (x.split("=", 1) if "=" in x else (x, x) for x in sys.argv[1:])] or DEFAULT
    for name, ip in targets:
        r = ntp_rtt(ip)
        if not r:
            print(f"{name:20s} brak odpowiedzi (UDP/123 zablokowane?)")
            continue
        jitter = statistics.mean(abs(r[i] - r[i - 1]) for i in range(1, len(r)))
        print(f"{name:20s} n={len(r):2d} min {min(r):6.1f} | med {statistics.median(r):6.1f} "
              f"| avg {statistics.mean(r):6.1f} | max {max(r):6.1f} | jitter {jitter:5.1f} ms")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
