"""
bch.py -- golden reference model for the Phase 3 BCH multi-bit corrector.

This file is the SOURCE OF TRUTH. The RTL in Phase 3 is generated from, or
checked against, the objects defined here; nothing in hardware is trusted until
it agrees with this model, which is itself verified in model/test_bch.py.

Phase 3a scope: the finite field GF(2^m), the BCH code construction (minimal
polynomials and the generator polynomial), and the systematic encoder. The
DECODER -- syndromes, the Berlekamp-Massey algorithm and the Chien search --
is Phase 3b and is deliberately not here yet.

===========================================================================
WHY BCH, AND WHY A FINITE FIELD
===========================================================================

Phase 1's Hsiao SEC-DED code has d_min = 4: it corrects one bit and detects
two, and that is a hard ceiling. Correcting t errors needs d_min >= 2t+1, so
double-error correction needs d_min >= 5 and that is simply a different, more
powerful code. BCH codes are the classical answer: a family of cyclic codes
with a *designed* minimum distance you dial in, at a parity cost of about m
bits per unit of correction strength.

The whole construction lives in a finite field GF(2^m). Here is the one idea
that makes that necessary. A binary codeword is a polynomial c(x) over GF(2)
(coefficients 0/1). We want to force it to have a prescribed set of roots --
that is what pins the minimum distance. But a polynomial over GF(2) generally
has no roots *in* GF(2): x^2 + x + 1 is never zero for x in {0,1}. Its roots
live in an extension field GF(2^m), exactly the way real-coefficient
polynomials have complex roots. So we build GF(2^m), pick an element alpha of
maximal order, and *define* the code as the polynomials that vanish at
alpha^1, alpha^2, ..., alpha^(2t). Forcing 2t consecutive powers of alpha to be
roots is the BCH bound: it guarantees d_min >= 2t + 1, hence t-error
correction. The encoder never leaves GF(2); the field is the lens through
which we design and later decode.

===========================================================================
GF(2^m): CONSTRUCTION
===========================================================================

Elements of GF(2^m) are polynomials of degree < m over GF(2), represented here
as m-bit integers (bit j is the coefficient of x^j). There are 2^m of them.

  - ADDITION is bitwise XOR. (Coefficient-wise mod 2; no carries. This is why
    characteristic-2 arithmetic is so cheap in hardware -- an adder is a row of
    XOR gates.)

  - MULTIPLICATION is polynomial multiplication reduced modulo an irreducible
    polynomial p(x) of degree m. "Irreducible" = does not factor over GF(2),
    the finite-field analogue of a prime; it is what makes the result a field
    (every nonzero element invertible) rather than just a ring.

A PRIMITIVE element alpha is one whose powers alpha^0, alpha^1, ... run through
every nonzero element before repeating -- it generates the multiplicative
group, which is cyclic of order 2^m - 1. For a primitive p(x), x itself (the
element alpha = 2) is primitive, so we can build two lookup tables by repeated
multiplication by alpha:

  EXP[i] = alpha^i     (the "antilog" table)
  LOG[a] = i such that alpha^i = a

and then multiply in O(1): a*b = EXP[(LOG[a] + LOG[b]) mod (2^m - 1)], with 0
handled separately. Hardware does not use these tables (it uses XOR/shift
circuits), but the model does, because they make correctness obvious.

We use m = 7, so GF(2^7) with 2^m - 1 = 127 nonzero elements. 127 is a Mersenne
PRIME, which is a small gift: the multiplicative group has prime order, so
every element except 1 has order exactly 127. That means (a) every irreducible
degree-7 polynomial is automatically primitive, and (b) every conjugacy class
{i, 2i, 4i, ...} of a nonzero exponent has exactly 7 members, so every minimal
polynomial below has degree exactly 7. The arithmetic stays tidy.

Default primitive polynomial: p(x) = x^7 + x^3 + 1  (0x89). Verified irreducible
and primitive by model/test_bch.py (the EXP table visits all 127 nonzero
elements exactly once).

===========================================================================
THE BCH CODE
===========================================================================

Over GF(2^7) the full primitive BCH code has block length n = 2^m - 1 = 127.
For t-error correction we require alpha^1 .. alpha^(2t) to be roots of every
codeword. The generator polynomial is

  g(x) = lcm( m_1(x), m_2(x), ..., m_{2t}(x) )

where m_i(x) is the MINIMAL POLYNOMIAL of alpha^i -- the smallest-degree
polynomial over GF(2) with alpha^i as a root. Because squaring permutes roots
within a conjugacy class (the Frobenius map a -> a^2 fixes GF(2)), m_{2i} = m_i,
so only the ODD indices contribute distinct factors:

  g(x) = product of the distinct polynomials among m_1, m_3, ..., m_{2t-1}.

Here each m_i (i != 0) has degree 7, and the odd classes are distinct, so

  deg g = 7 * t         ->   n - k_full = 7t parity bits.

  t = 2:  deg g = 14,  BCH(127, 113)
  t = 4:  deg g = 28,  BCH(127, 99)

SHORTENING. We want to protect the same 64-bit word the rest of the project
uses, for a clean strength-vs-area comparison against the Phase 1 SEC-DED(72,64)
and its 8 parity bits. A shortened BCH code fixes the top (k_full - k) message
positions to zero and drops them; the parity count and the correction power t
are unchanged. With k = 64:

  t = 2:  BCH(78, 64), 14 parity bits   (vs 8 for SEC-DED's t = 1)
  t = 4:  BCH(92, 64), 28 parity bits

SYSTEMATIC ENCODING. With g(x) of degree r = n - k, the systematic codeword is

  c(x) = m(x) * x^r  +  [ m(x) * x^r  mod  g(x) ]

The first term places the k message bits in the high positions unchanged; the
remainder is the r parity bits in the low positions. It is one polynomial
division over GF(2), which in hardware is a length-r LFSR -- the same structure
as a CRC, for the same reason. By construction g(x) divides c(x), so c(x) has
all the designed roots and is a valid codeword.
"""

from functools import reduce


# ---------------------------------------------------------------------------
# GF(2^m)
# ---------------------------------------------------------------------------
class GF2m:
    """The finite field GF(2^m) with a chosen primitive polynomial.

    Elements are integers in [0, 2^m). Addition is XOR. Multiplication uses
    EXP/LOG tables built by repeated multiplication by the primitive element
    alpha = x = 2.
    """

    def __init__(self, m=7, prim_poly=0b10001001):   # x^7 + x^3 + 1
        self.m = m
        self.prim_poly = prim_poly
        self.n = (1 << m) - 1                 # size of the multiplicative group
        self.exp = [0] * (2 * self.n)         # doubled so mul needs no mod
        self.log = [0] * (self.n + 1)         # log[0] is unused (sentinel)

        x = 1
        for i in range(self.n):
            self.exp[i] = x
            self.log[x] = i
            x <<= 1
            if x & (1 << m):                  # degree reached m: reduce mod p(x)
                x ^= prim_poly
        # second copy so exp[i + j] is valid for i, j in [0, n)
        for i in range(self.n, 2 * self.n):
            self.exp[i] = self.exp[i - self.n]
        self.log[0] = None                    # 0 has no logarithm

    # -- field operations ---------------------------------------------------
    @staticmethod
    def add(a, b):
        return a ^ b                          # characteristic 2

    sub = add                                 # additive inverse of x is x

    def mul(self, a, b):
        if a == 0 or b == 0:
            return 0
        return self.exp[self.log[a] + self.log[b]]

    def inv(self, a):
        if a == 0:
            raise ZeroDivisionError("0 has no multiplicative inverse")
        return self.exp[self.n - self.log[a]]

    def div(self, a, b):
        return self.mul(a, self.inv(b))

    def pow(self, a, e):
        if a == 0:
            return 1 if e == 0 else 0
        return self.exp[(self.log[a] * e) % self.n]

    def alpha_pow(self, i):
        """alpha^i for any integer i (reduced into the cycle)."""
        return self.exp[i % self.n]

    def order(self, a):
        """Multiplicative order of a nonzero element."""
        if a == 0:
            raise ValueError("0 has no order")
        o, cur = 1, a
        while cur != 1:
            cur = self.mul(cur, a)
            o += 1
        return o

    # -- a general field utility, used to check codeword roots and (later)
    #    to compute syndromes -------------------------------------------------
    def poly_eval_gf2(self, coeff_bits, x):
        """Evaluate a GF(2)-coefficient polynomial (given as a bitmask, bit j =
        coefficient of x^j) at the field element x, returning a field element.

        c(x) = XOR over set bits j of x^j. Horner is unnecessary with the EXP
        table: each term is a single table lookup.
        """
        acc = 0
        j = 0
        while coeff_bits:
            if coeff_bits & 1:
                acc ^= self.pow(x, j)
            coeff_bits >>= 1
            j += 1
        return acc


# ---------------------------------------------------------------------------
# GF(2)[x] polynomial helpers (binary-coefficient polynomials as bitmasks)
# ---------------------------------------------------------------------------
def gf2_deg(a):
    return a.bit_length() - 1                 # deg(0) = -1


def gf2_mul(a, b):
    """Carry-less (XOR) polynomial multiplication over GF(2)."""
    r = 0
    while b:
        if b & 1:
            r ^= a
        b >>= 1
        a <<= 1
    return r


def gf2_mod(a, g):
    """Remainder of a(x) divided by g(x), both GF(2) polynomials as bitmasks."""
    dg = gf2_deg(g)
    if dg < 0:
        raise ZeroDivisionError("division by the zero polynomial")
    while a and gf2_deg(a) >= dg:
        a ^= g << (gf2_deg(a) - dg)
    return a


# ---------------------------------------------------------------------------
# BCH code
# ---------------------------------------------------------------------------
class BCHCode:
    """A t-error-correcting binary BCH code over gf, shortened to k data bits.

    Attributes set at construction:
      t        correction strength (errors guaranteed correctable)
      k        message length in bits (shortened)
      n_full   = 2^m - 1, the unshortened block length
      r        = n - k = deg(g), the number of parity bits
      n        = k + r, the shortened block length
      g        generator polynomial as a GF(2) bitmask (bit 0 = constant term)
      roots    the designed roots [alpha^1 .. alpha^(2t)] as field elements
    """

    def __init__(self, gf: GF2m, t=2, k=64):
        self.gf = gf
        self.t = t
        self.k = k
        self.n_full = gf.n

        # Minimal polynomial of alpha^i: product of (x - alpha^c) over the
        # conjugacy class c in {i, 2i, 4i, ...} (mod n_full). The product comes
        # out with GF(2) coefficients; we return it as a bitmask.
        # g(x) = lcm of the minimal polys of alpha^1 .. alpha^(2t). Each minimal
        # poly is irreducible, and m_{2i} = m_i, so the distinct ones are
        # coprime and their lcm is simply their product.
        self._minpoly_cache = {}
        g = 1
        seen = set()
        for i in range(1, 2 * t + 1):
            mp = self.minimal_poly(i)
            if mp not in seen:
                seen.add(mp)
                g = gf2_mul(g, mp)
        self.g = g
        self.r = gf2_deg(g)
        self.n = k + self.r
        self.roots = [gf.alpha_pow(i) for i in range(1, 2 * t + 1)]

        if self.n > self.n_full:
            raise ValueError(
                f"shortened length n={self.n} exceeds n_full={self.n_full}; "
                f"reduce k or t")

    # -- construction -------------------------------------------------------
    def conjugacy_class(self, i):
        """The cyclotomic coset of i mod n_full under doubling."""
        n = self.n_full
        cls = []
        c = i % n
        while c not in cls:
            cls.append(c)
            c = (c * 2) % n
        return cls

    def minimal_poly(self, i):
        """Minimal polynomial of alpha^i over GF(2), as a GF(2) bitmask."""
        key = tuple(sorted(self.conjugacy_class(i)))
        if key in self._minpoly_cache:
            return self._minpoly_cache[key]

        gf = self.gf
        # Build product of (x + alpha^c) over the class, with GF(2^m)
        # coefficients; it must collapse to GF(2) coefficients.
        poly = [1]                                   # coefficient list, low first
        for c in key:
            root = gf.alpha_pow(c)
            new = [0] * (len(poly) + 1)
            for j, coeff in enumerate(poly):
                new[j] ^= gf.mul(coeff, root)        # * root (the + alpha^c term)
                new[j + 1] ^= coeff                  # * x
            poly = new

        # Collapse to a bitmask, checking every coefficient is 0 or 1.
        mask = 0
        for j, coeff in enumerate(poly):
            if coeff not in (0, 1):
                raise AssertionError(
                    f"minimal poly of alpha^{i} has non-binary coeff {coeff}")
            if coeff:
                mask |= (1 << j)
        self._minpoly_cache[key] = mask
        return mask

    def generator_poly(self):
        return self.g

    # -- encoding -----------------------------------------------------------
    def encode(self, data):
        """Systematic encode. data is a k-bit integer (bit 0 = first message
        bit). Returns the n-bit codeword: message in the high k bits, parity in
        the low r bits.
        """
        if data < 0 or data >= (1 << self.k):
            raise ValueError("data out of range for k bits")
        shifted = data << self.r                     # m(x) * x^r
        parity = gf2_mod(shifted, self.g)            # mod g(x), deg < r
        return shifted | parity                      # low r bits were zero

    def parity(self, data):
        return gf2_mod(data << self.r, self.g)

    def is_codeword(self, c):
        """True iff c (n-bit integer) vanishes at every designed root."""
        return all(self.gf.poly_eval_gf2(c, root) == 0 for root in self.roots)

    # -- decoding (Phase 3b) ------------------------------------------------
    #
    # The decode is the classic three-step BCH pipeline. The one simplification
    # worth stating up front: this is a BINARY code, so every error value is 1.
    # An error either flipped a bit or it did not; there is no magnitude to
    # solve for. That removes the Forney step entirely -- once we know WHERE the
    # errors are, we just flip those bits. All the work is in finding the
    # locations.
    #
    # Everything below depends on the received word ONLY through its syndromes,
    # and the syndromes depend only on the error pattern:
    #     S_i = r(alpha^i) = (c + e)(alpha^i) = c(alpha^i) + e(alpha^i)
    #                      = 0 + e(alpha^i) = e(alpha^i),
    # because every codeword c vanishes at the designed roots. So the decoder's
    # behaviour on codeword c with error e is identical to its behaviour on the
    # zero codeword with the same e -- which is exactly why the tests can sweep
    # error patterns on the all-zero word and cover every codeword at once.

    def syndromes(self, received):
        """S_1 .. S_{2t}, each a field element. All zero iff `received` already
        satisfies the parity checks (no detectable error)."""
        gf = self.gf
        return [gf.poly_eval_gf2(received, gf.alpha_pow(i))
                for i in range(1, 2 * self.t + 1)]

    def _berlekamp_massey(self, S):
        """Find the error-locator polynomial sigma(x) from the syndromes.

        This is Massey's LFSR-synthesis form of Berlekamp-Massey: it builds the
        shortest linear recurrence that generates S_1, S_2, ... . For BCH that
        recurrence's connection polynomial IS the error locator

            sigma(x) = prod_l (1 + X_l * x),   X_l = alpha^(position of error l),

        and its degree L is the number of errors. Characteristic 2 simplifies
        the usual subtraction to XOR. sigma is returned low-coefficient-first.
        """
        gf = self.gf
        C = [1]              # connection polynomial (becomes sigma)
        B = [1]              # last C from before the previous length change
        L = 0                # current register length == deg so far
        m = 1                # steps since the last length change
        b = 1                # discrepancy at that last length change

        for n in range(len(S)):
            # discrepancy d = S_n + sum_{i=1..L} C_i * S_{n-i}
            d = S[n]
            for i in range(1, L + 1):
                if i < len(C):
                    d ^= gf.mul(C[i], S[n - i])

            if d == 0:
                m += 1
            else:
                # C(x) <- C(x) + (d/b) * x^m * B(x)   (minus is plus in GF(2^m))
                coef = gf.div(d, b)
                need = len(B) + m
                if len(C) < need:
                    C = C + [0] * (need - len(C))
                T = C[:]
                for i, bi in enumerate(B):
                    C[i + m] ^= gf.mul(coef, bi)
                if 2 * L <= n:
                    L = n + 1 - L
                    B = T
                    b = d
                    m = 1
                else:
                    m += 1

        while len(C) > 1 and C[-1] == 0:
            C.pop()
        return C, L

    def _chien_search(self, sigma):
        """Error positions: every j in [0, n) with sigma(alpha^{-j}) = 0.

        A root of sigma is X_l^{-1} = alpha^{-position}, so a zero at alpha^{-j}
        means position j is in error. (The hardware version evaluates all
        positions in parallel each cycle; here we just loop.)
        """
        gf = self.gf
        positions = []
        for j in range(self.n):
            x = gf.alpha_pow((-j) % gf.n)
            val = 0
            xp = 1
            for coeff in sigma:
                if coeff:
                    val ^= gf.mul(coeff, xp)
                xp = gf.mul(xp, x)
            if val == 0:
                positions.append(j)
        return positions

    def decode(self, received):
        """Decode an n-bit received word. Returns a dict:
            data          the k recovered message bits (high bits of corrected)
            corrected     the n-bit corrected codeword (== received if clean)
            n_errors      number of bits flipped, or None if uncorrectable
            uncorrectable True if the word could not be safely corrected
            positions     list of corrected bit indices (when correctable)
        """
        r = self.r
        S = self.syndromes(received)

        if all(s == 0 for s in S):
            return {'data': received >> r, 'corrected': received,
                    'n_errors': 0, 'uncorrectable': False, 'positions': []}

        sigma, L = self._berlekamp_massey(S)

        # More than t located errors, or a locator whose number of in-range
        # roots does not match its degree, means we are outside the guaranteed
        # radius: detect, do not guess.
        if L > self.t:
            return {'data': received >> r, 'corrected': received,
                    'n_errors': None, 'uncorrectable': True, 'positions': []}

        positions = self._chien_search(sigma)
        if len(positions) != L:
            return {'data': received >> r, 'corrected': received,
                    'n_errors': None, 'uncorrectable': True, 'positions': []}

        corrected = received
        for j in positions:
            corrected ^= (1 << j)

        # Final guard: the result must actually be a codeword. This catches the
        # miscorrection corner where BM/Chien produced a consistent-looking but
        # wrong locator for an out-of-range error pattern.
        if not self.is_codeword(corrected):
            return {'data': received >> r, 'corrected': received,
                    'n_errors': None, 'uncorrectable': True, 'positions': []}

        return {'data': corrected >> r, 'corrected': corrected,
                'n_errors': len(positions), 'uncorrectable': False,
                'positions': positions}


# ---------------------------------------------------------------------------
# Convenience constructors for the two Phase 3 configurations
# ---------------------------------------------------------------------------
def bch_t2(k=64):
    return BCHCode(GF2m(), t=2, k=k)


def bch_t4(k=64):
    return BCHCode(GF2m(), t=4, k=k)


if __name__ == "__main__":
    gf = GF2m()
    print(f"GF(2^{gf.m}) with p(x)=0x{gf.prim_poly:02X}, "
          f"{gf.n} nonzero elements")
    for t in (2, 4):
        code = BCHCode(gf, t=t, k=64)
        print(f"  BCH t={t}: n={code.n} k={code.k} r={code.r} "
              f"(deg g={gf2_deg(code.g)}), g=0x{code.g:0X}")
