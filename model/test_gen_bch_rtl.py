"""
Drift guard for the generated BCH sources.

rtl/ecc_bch_pkg.sv and tb/vectors/bch_t{2,4}_vectors.txt are GENERATED from
model/bch.py by model/gen_bch_rtl.py and checked into git. This test
regenerates them in memory and byte-compares, so a hand-edit of a generated
file, or a model change without a regenerate, fails the build instead of
silently letting the RTL and its reference describe different codes.

Run:  python model/test_gen_bch_rtl.py
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_bch_rtl
from bch import GF2m, BCHCode

REPO = gen_bch_rtl.REPO


def main():
    gf = GF2m()
    codes = {t: BCHCode(gf, t=t, k=gen_bch_rtl.K) for t in gen_bch_rtl.CONFIGS}
    expected = {
        "rtl/ecc_bch_pkg.sv": gen_bch_rtl.gen_pkg(codes),
        "tb/vectors/bch_t2_vectors.txt": gen_bch_rtl.gen_vectors(codes[2], seed=0xB2),
        "tb/vectors/bch_t4_vectors.txt": gen_bch_rtl.gen_vectors(codes[4], seed=0xB4),
    }

    failures = []
    for rel, want in expected.items():
        path = os.path.join(REPO, rel)
        if not os.path.exists(path):
            failures.append(f"{rel}: missing")
            print(f"  [FAIL] {rel}: missing")
            continue
        with open(path, newline="") as f:
            got = f.read().replace("\r\n", "\n")
        if got == want:
            print(f"  [PASS] {rel}: up to date ({len(want.splitlines())} lines)")
        else:
            gl, wl = got.splitlines(), want.splitlines()
            where = "length differs"
            for i, (a, b) in enumerate(zip(gl, wl), 1):
                if a != b:
                    where = f"first diff at line {i}:\n    on disk: {a!r}\n    model  : {b!r}"
                    break
            failures.append(rel)
            print(f"  [FAIL] {rel}: STALE -- {where}")

    print()
    if failures:
        print("GENERATED BCH SOURCES ARE STALE")
        print("Run:  python model/gen_bch_rtl.py")
        sys.exit(1)
    print("All generated BCH sources match the golden model.")


if __name__ == "__main__":
    print("Checking generated BCH sources against model/bch.py")
    main()
