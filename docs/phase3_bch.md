# Phase 3 design notes -- BCH multi-bit corrector

Phase 3 lifts the `d_min = 4` ceiling that Phases 1 and 2 inherited. Hsiao
SEC-DED corrects one bit and detects two; BCH corrects `t` bits, with `t` a
design knob. This document is the "defend every line" companion to the golden
model in `model/bch.py`. Phase 3a (this commit) covers the finite field, the
code construction and the encoder; the decoder is Phase 3b.

---

## 1. Why one bit is not enough, and why a new code is needed

Correcting `t` errors needs `d_min >= 2t + 1`: the Hamming balls of radius `t`
around each codeword must not overlap, and two codewords `2t` apart would share
a point exactly `t` from each. Hsiao's `d_min = 4` gives `t = 1` with one bit of
detection to spare. You cannot squeeze `t = 2` out of it by cleverness; you need
`d_min >= 5`, which is a genuinely more powerful code.

BCH codes are the classical family that delivers a *designed* minimum distance.
You choose `t`; the construction gives you a code with `d_min >= 2t + 1` for
about `m` parity bits per unit of `t`. That tunability -- the same machinery at
`t = 2` and `t = 4` -- is exactly what this project wants for the Phase 5
strength-vs-area study.

---

## 2. The finite field GF(2^m), and why the code needs it

A binary codeword is a polynomial `c(x)` over GF(2) (coefficients 0 or 1). BCH
pins the minimum distance by *forcing* each codeword to have a prescribed set of
roots. The catch: a polynomial over GF(2) usually has no roots in GF(2) --
`x^2 + x + 1` is `1` at both `x = 0` and `x = 1`. Its roots live in an extension
field `GF(2^m)`, the characteristic-2 analogue of how real polynomials have
complex roots. So we build `GF(2^m)`, find an element `alpha` whose powers run
through every nonzero element, and define the code as the polynomials that
vanish at `alpha^1, ..., alpha^(2t)`.

### Construction

Elements of `GF(2^m)` are degree-`< m` polynomials over GF(2), stored as `m`-bit
integers (bit `j` = coefficient of `x^j`).

- **Addition is XOR** -- coefficient-wise mod 2, no carries. In hardware an
  adder is just a row of XOR gates, which is why characteristic-2 arithmetic is
  so cheap.
- **Multiplication** is polynomial multiplication reduced modulo an
  **irreducible** polynomial `p(x)` of degree `m`. Irreducible = does not factor
  over GF(2) (the finite-field analogue of prime); it is what makes every
  nonzero element invertible, i.e. makes this a field rather than just a ring.

A **primitive** element `alpha` has powers `alpha^0, alpha^1, ...` that hit every
nonzero element before repeating. For a primitive `p(x)`, `alpha = x` (the
integer `2`) is primitive, so two tables built by repeated multiplication give
O(1) arithmetic:

```
EXP[i] = alpha^i          LOG[a] = i such that alpha^i = a
a * b  = EXP[(LOG[a] + LOG[b]) mod (2^m - 1)]      (0 handled separately)
```

The model uses these tables because they make correctness obvious; the RTL will
use XOR/shift circuits instead, and be checked against the model.

### Why m = 7 here

We use `GF(2^7)`: `2^m - 1 = 127` nonzero elements. 127 is a **Mersenne prime**,
which tidies everything:

- the multiplicative group has prime order, so every element except `1` has
  order exactly 127 -- hence *every* irreducible degree-7 polynomial is
  automatically primitive;
- every cyclotomic coset `{i, 2i, 4i, ...}` of a nonzero exponent has exactly
  7 members, so every minimal polynomial below has degree exactly 7.

Primitive polynomial: `p(x) = x^7 + x^3 + 1` (`0x89`). The test confirms it is
primitive by checking the EXP table visits all 127 nonzero elements once.

---

## 3. The BCH construction

Over `GF(2^7)` the full primitive BCH code has block length `n = 2^m - 1 = 127`.
For `t`-error correction we require `alpha^1, ..., alpha^(2t)` to be roots of
every codeword. The generator polynomial collects the minimal polynomials of
those powers:

```
g(x) = lcm( m_1(x), m_2(x), ..., m_{2t}(x) )
```

`m_i(x)` is the **minimal polynomial** of `alpha^i`: the lowest-degree GF(2)
polynomial with `alpha^i` as a root. It is the product of `(x - alpha^c)` over
the conjugacy class `c in {i, 2i, 4i, ...}`, and although that product is formed
in `GF(2^m)`, it collapses to GF(2) coefficients -- the model asserts this on
every coefficient.

The Frobenius map `a -> a^2` permutes roots within a class and fixes GF(2), so
`m_{2i} = m_i`: only the **odd** indices contribute distinct factors. Here the
odd classes `1, 3, 5, 7` are distinct and each `m_i` has degree 7, so

```
deg g = 7t   ->   n - k_full = 7t parity bits
  t = 2:  BCH(127, 113),  g = 0x4377      (deg 14)
  t = 4:  BCH(127, 99),   g = 0x1C9C26B9  (deg 28)
```

A nice self-check the test makes: `m_1(x)` comes out equal to `p(x)` itself,
because `alpha` is by definition a root of the primitive polynomial.

### Shortening to 64 data bits

The rest of the project uses a 64-bit word, and keeping it here makes the
correction-strength-vs-area comparison against SEC-DED(72,64) direct. A
**shortened** BCH code fixes the top `k_full - k` message positions to zero and
drops them; the parity count and `t` are unchanged, and encoding/decoding are
identical on the bits that remain. With `k = 64`:

| code | n | k | parity bits | corrects |
|---|---|---|---|---|
| SEC-DED (Phase 1) | 72 | 64 | 8 | t = 1 |
| BCH t=2 | 78 | 64 | 14 | t = 2 |
| BCH t=4 | 92 | 64 | 28 | t = 4 |

The parity cost roughly doubles from `t = 2` to `t = 4` (14 -> 28), which is the
`7t` relationship made concrete and the heart of the Phase 5 tradeoff.

---

## 4. Systematic encoding

With `g(x)` of degree `r = n - k`, the systematic codeword is

```
c(x) = m(x) * x^r  +  [ m(x) * x^r  mod  g(x) ]
```

The first term drops the `k` message bits into the high positions unchanged; the
remainder is the `r` parity bits in the low positions. It is a single GF(2)
polynomial division -- in hardware a length-`r` LFSR, the same structure as a
CRC and for the same reason. By construction `g(x)` divides `c(x)`, so the
codeword carries all the designed roots.

The model checks this the honest way: it does not merely trust the division, it
evaluates each encoded word at every designed root `alpha^1 .. alpha^(2t)` and
confirms the result is zero -- the defining property of a BCH codeword.

---

## 5. What Phase 3a verifies

`python model/test_bch.py` -- 57 checks, 0 failures:

- **Field**: EXP/LOG are inverse; `alpha` is primitive (order 127, EXP covers
  all 127 nonzero elements); the field axioms hold (commutative over all 128^2
  pairs; associative/distributive on 20k random triples; inverses for all
  nonzero; Frobenius `(a+b)^2 = a^2+b^2` over all pairs; `a^127 = 1`).
- **Minimal polynomials**: each `alpha^i` is a root of `m_i`; `deg m_i = 7`;
  `m_i` vanishes on the whole conjugacy class; `m_1 = p(x)`.
- **Generator**: `deg g = 7t`; `g` vanishes at all `2t` designed roots; `g`
  divides `x^127 + 1`.
- **Encoder** (both `t = 2` and `t = 4`, ~3000 messages each): systematic layout,
  parity confined to the low `r` bits, GF(2)-linearity, and -- the key one --
  every codeword vanishes at all designed roots.

## 6. What comes next (Phase 3b, not in this commit)

The decoder, in the golden model first:

1. **Syndromes** `S_i = r(alpha^i)` for `i = 1..2t` -- already one call to the
   field's `poly_eval_gf2`. Nonzero syndromes mean errors.
2. **Berlekamp-Massey** to find the error-locator polynomial from the syndromes.
3. **Chien search** to find its roots, whose reciprocals point at the error
   positions.
4. For binary BCH the error values are all 1, so flipping those positions
   corrects the word; no Forney step is needed.

Only once that is verified exhaustively in the model (correct up to `t`, flag
`t + 1`) does any of it become RTL.
