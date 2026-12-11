#!/usr/bin/env python3
"""Turn the EVIDENCE lines of test_kaslr_evidence.py into a Markdown summary.

Usage: summarize_evidence.py <log file>  (prints Markdown, exits 1 if the
evidence does not show what the PR claims)
"""

import re
import statistics
import sys
from collections import defaultdict

LINE = re.compile(
    r"EVIDENCE kernel=(\S+) kaslr=(on|off) boot=\d+ addr=(0x[0-9a-f]+) boot_us=(-?\d+)"
)
LINK_ADDR = 0x100_0000
ALIGN = 0x100_0000


def main(path):
    runs = defaultdict(list)
    with open(path, encoding="utf-8", errors="replace") as log:
        for line in log:
            m = LINE.search(line)
            if m:
                runs[(m[1], m[2])].append((int(m[3], 16), int(m[4])))
    if not runs:
        print("No EVIDENCE lines found (no 6.12+ guest kernel, or the test failed).")
        return 1

    ok = True
    print("| Guest kernel | physical_kaslr | Boots | Distinct kernel addresses "
          "| Lowest / highest address | Boot time median (p90) |")
    print("|---|---|---|---|---|---|")
    for (kernel, kaslr), boots in sorted(runs.items()):
        addrs = [a for a, _ in boots]
        times = sorted(t for _, t in boots if t >= 0)
        if times:
            p90 = times[min(len(times) - 1, int(len(times) * 0.9))]
            boot = f"{statistics.median(times) / 1000:.1f} ms ({p90 / 1000:.1f} ms)"
        else:
            boot = "n/a"
        print(f"| {kernel} | {kaslr} | {len(boots)} | {len(set(addrs))} "
              f"| {min(addrs):#x} / {max(addrs):#x} | {boot} |")
        if kaslr == "off" and set(addrs) != {LINK_ADDR}:
            print(f"\nUNEXPECTED: {kernel} without KASLR not always at {LINK_ADDR:#x}")
            ok = False
        if kaslr == "on":
            if len(set(addrs)) < 2:
                print(f"\nUNEXPECTED: {kernel} with KASLR always at the same address")
                ok = False
            if any(a % ALIGN or a < LINK_ADDR for a in addrs):
                print(f"\nUNEXPECTED: {kernel} with KASLR at a misaligned address")
                ok = False

    print("\nKernel address = start of \"Kernel code\" in the guest's /proc/iomem. "
          "Boot time = Firecracker's boot timer device (as in test_boottime.py).")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
