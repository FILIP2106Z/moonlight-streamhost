#!/usr/bin/env python3
"""Wypełnia VRAM do maksimum i sprawdza, czy alokacja/zwolnienie działa.

Wymaga: pip install cupy-cuda12x  (dopasuj do CUDA: cupy-cuda11x / -cuda12x)
Użycie:  python3 vram-fill.py [--hold 5]
"""
import sys, time

import cupy as cp

HOLD = 5
if "--hold" in sys.argv:
    HOLD = int(sys.argv[sys.argv.index("--hold") + 1])

free, total = cp.cuda.runtime.memGetInfo()
print(f"start: free {free / 2**20:.0f} MiB / total {total / 2**20:.0f} MiB")

chunk = 512 * 2**20
blocks: list = []
t0 = time.time()
try:
    while True:
        blocks.append(cp.empty(chunk // 4, dtype=cp.float32))
        if cp.cuda.runtime.memGetInfo()[0] < 300 * 2**20:
            break
except cp.cuda.memory.OutOfMemoryError:
    print("OutOfMemory — to oczekiwane przy dopełnianiu do końca")

free, _ = cp.cuda.runtime.memGetInfo()
used = total - free
print(f"zajęte {used / 2**20:.0f} MiB ({100 * used / total:.0f} %), bloków: {len(blocks)}, czas {time.time() - t0:.1f}s")

blocks[0][:] = 1.0
cp.cuda.Device().synchronize()
print(f"zapis do VRAM OK, trzymam {HOLD}s")
time.sleep(HOLD)

blocks.clear()
cp.get_default_memory_pool().free_all_blocks()
print(f"po zwolnieniu: free {cp.cuda.runtime.memGetInfo()[0] / 2**20:.0f} MiB")
