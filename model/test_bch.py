"""
test_bch.py -- verification of the Phase 3a golden model (model/bch.py).

Covers the finite field GF(2^7), the BCH construction (minimal polynomials and
the generator polynomial), and the systematic encoder. The decoder is Phase 3b
and is not exercised here.

Everything is MEASURED, not asserted by hand: field axioms are checked over the
whole field where that is cheap (127 or 127^2 cases), and the encoder is
checked by confirming every codeword actually vanishes at the designed roots --
the defining property of a BCH codeword -- rather than by trusting the division.
"""

import random
from bch import GF2m, BCHCode, gf2_deg, gf2_mod

random.seed(20260301)

_run = 0
_fail = 0


def check(cond, msg):
    global _run, _fail
    _run += 1
    if not cond:
        _fail += 1
        print(f"  FAIL: {msg}")


def section(title):
    print(f"\n{title}")


# ===========================================================================
gf = GF2m()                       # GF(2^7), p(x) = x^7 + x^3 + 1
N = gf.n                          # 127
ALL = range(1, N + 1)             # the 127 nonzero elements

print("=" * 70)
print(f"test_bch -- GF(2^{gf.m}), p(x)=0x{gf.prim_poly:02X}, {N} nonzero elements")
print("=" * 70)

# -- 1. EXP/LOG tables and primitivity --------------------------------------
section("1. Field tables and primitivity")
check(all(gf.exp[gf.log[a]] == a for a in ALL), "exp(log(a)) == a")
check(all(gf.log[gf.exp[i]] == i for i in range(N)), "log(exp(i)) == i")
check(gf.exp[0] == 1, "alpha^0 == 1")
check(all(gf.exp[i] != 1 for i in range(1, N)),
      "alpha^i != 1 for 0 < i < 127 (alpha is primitive)")
check(len(set(gf.exp[i] for i in range(N))) == N,
      "EXP visits all 127 nonzero elements exactly once (p(x) primitive)")
check(gf.order(2) == N, "order(alpha) == 127")

# -- 2. Field axioms --------------------------------------------------------
section("2. Field axioms (commutative field, characteristic 2)")
check(all(gf.add(a, a) == 0 for a in range(N + 1)), "a + a == 0")
check(all(gf.mul(a, 1) == a for a in range(N + 1)), "a * 1 == a")
check(all(gf.mul(a, 0) == 0 for a in range(N + 1)), "a * 0 == 0")
check(all(gf.mul(gf.inv(a), a) == 1 for a in ALL), "a^-1 * a == 1")
# commutativity across the whole field
comm = all(gf.mul(a, b) == gf.mul(b, a)
           for a in range(N + 1) for b in range(N + 1))
check(comm, "multiplication commutative (all 128^2 pairs)")
# associativity and distributivity on a random sample
ok_assoc = ok_dist = True
for _ in range(20000):
    a = random.randint(0, N)
    b = random.randint(0, N)
    c = random.randint(0, N)
    if gf.mul(gf.mul(a, b), c) != gf.mul(a, gf.mul(b, c)):
        ok_assoc = False
    if gf.mul(a, gf.add(b, c)) != gf.add(gf.mul(a, b), gf.mul(a, c)):
        ok_dist = False
check(ok_assoc, "multiplication associative (20k random triples)")
check(ok_dist, "distributive law (20k random triples)")
# Frobenius: squaring is additive in characteristic 2
frob = all(gf.pow(gf.add(a, b), 2) == gf.add(gf.pow(a, 2), gf.pow(b, 2))
           for a in range(N + 1) for b in range(N + 1))
check(frob, "(a+b)^2 == a^2 + b^2 (Frobenius, all pairs)")
check(all(gf.pow(a, 2) == gf.mul(a, a) for a in range(N + 1)),
      "pow(a,2) == a*a")
check(all(gf.pow(a, N) == 1 for a in ALL),
      "a^127 == 1 for all nonzero a (Lagrange)")

# -- 3. Minimal polynomials -------------------------------------------------
section("3. Minimal polynomials")
code4 = BCHCode(gf, t=4, k=64)    # t=4 exercises alpha^1..alpha^8
# m_1(x) is the primitive polynomial itself, since alpha is a root of p(x)
check(code4.minimal_poly(1) == gf.prim_poly,
      f"m_1(x) == p(x) (0x{gf.prim_poly:02X})")
for i in range(1, 9):
    mp = code4.minimal_poly(i)
    check(gf.poly_eval_gf2(mp, gf.alpha_pow(i)) == 0,
          f"alpha^{i} is a root of m_{i}(x)")
    check(gf2_deg(mp) == 7,
          f"deg m_{i}(x) == 7 (conjugacy class size)")
# the minimal poly must also kill the whole conjugacy class
for i in (1, 3, 5, 7):
    mp = code4.minimal_poly(i)
    cls = code4.conjugacy_class(i)
    check(all(gf.poly_eval_gf2(mp, gf.alpha_pow(c)) == 0 for c in cls),
          f"m_{i}(x) vanishes on the whole class {sorted(cls)}")

# -- 4. Generator polynomial ------------------------------------------------
section("4. Generator polynomial")
for t in (2, 4):
    code = BCHCode(gf, t=t, k=64)
    check(gf2_deg(code.g) == 7 * t, f"t={t}: deg g == 7t == {7 * t}")
    check(all(gf.poly_eval_gf2(code.g, r) == 0 for r in code.roots),
          f"t={t}: g vanishes at alpha^1..alpha^{2 * t} (the designed roots)")
    # g | x^127 - 1  (over GF(2), that is x^127 + 1); a BCH generator must
    # divide the full cyclic length's x^n_full + 1
    xn_plus_1 = (1 << N) | 1
    check(gf2_mod(xn_plus_1, code.g) == 0, f"t={t}: g | (x^127 + 1)")
    check(code.n == code.k + 7 * t, f"t={t}: n == k + 7t == {code.k + 7 * t}")

# -- 5. Systematic encoder --------------------------------------------------
section("5. Systematic encoder")

def corner_data(k):
    vals = [0, 1, (1 << k) - 1]
    vals += [1 << b for b in range(0, k, 7)]          # scattered single bits
    vals += [sum(1 << b for b in range(0, k, 2))]     # alternating
    vals += [random.getrandbits(k) for _ in range(3000)]
    return vals

for t in (2, 4):
    code = BCHCode(gf, t=t, k=64)
    r = code.r
    data_set = corner_data(code.k)

    check(code.encode(0) == 0, f"t={t}: encode(0) == 0")

    ok_sys = ok_root = ok_div = ok_shape = True
    for d in data_set:
        c = code.encode(d)
        if (c >> r) != d:
            ok_sys = False                            # message sits in high bits
        if c != ((d << r) | (c & ((1 << r) - 1))):
            ok_shape = False                          # parity sits in low r bits
        if not code.is_codeword(c):
            ok_root = False                           # vanishes at designed roots
        if gf2_mod(c, code.g) != 0:
            ok_div = False                            # g | c(x)
    check(ok_sys, f"t={t}: codeword high {code.k} bits == data (systematic)")
    check(ok_shape, f"t={t}: parity confined to low {r} bits")
    check(ok_root, f"t={t}: every codeword vanishes at all {2 * t} designed roots")
    check(ok_div, f"t={t}: g(x) divides every codeword c(x)")

    # linearity: encode is GF(2)-linear
    ok_lin = True
    for _ in range(3000):
        a = random.getrandbits(code.k)
        b = random.getrandbits(code.k)
        if code.encode(a ^ b) != (code.encode(a) ^ code.encode(b)):
            ok_lin = False
    check(ok_lin, f"t={t}: encode(a^b) == encode(a)^encode(b) (linear)")

    print(f"    t={t}: BCH({code.n},{code.k}) r={r} parity bits, "
          f"tested {len(data_set)} messages")

# ===========================================================================
print("\n" + "=" * 70)
print(f"SUMMARY: {_run} checks run, {_fail} failed")
print("=" * 70)
if _fail:
    print("*** MODEL TEST FAILED ***")
    raise SystemExit(1)
print("*** ALL MODEL CHECKS PASSED ***")
