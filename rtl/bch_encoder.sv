// ---------------------------------------------------------------------------
// bch_encoder.sv
//
// Systematic binary BCH encoder, combinational: zero-cycle latency, like the
// Phase 1 Hsiao encoder, because an in-line engine on a parallel data word must
// add propagation delay, not a stall.
//
// FROM LFSR TO PARALLEL XOR TREES
// -------------------------------
// The textbook BCH encoder is a length-R LFSR that shifts the K message bits
// through, leaving the parity r(x) = m(x) * x^R mod g(x) in its registers after
// K cycles. That is area-minimal but serial. Here the data word arrives all at
// once, so the LFSR is UNROLLED: because the remainder is linear over GF(2),
//
//     r(x) = ( sum_j data[j] * x^(R+j) ) mod g(x)
//          = XOR over set data bits j of ( x^(R+j) mod g(x) )
//
// Each data bit j contributes a fixed R-bit pattern CONTRIB[j] = x^(R+j) mod g,
// and the parity is just the XOR of the contributions of the set data bits.
// Transposed, parity bit i is one XOR tree over the data bits whose CONTRIB has
// bit i set -- structurally identical to the Hsiao encoder, just with a
// different, g-derived matrix.
//
// The matrix is not hand-written or generated into a table: the module is
// parameterized by the generator polynomial G alone and derives CONTRIB from it
// at elaboration. g(x) is the code's definition, emitted from the golden model
// into ecc_bch_pkg; everything else follows from it and is checked against the
// model's vectors in tb_bch_enc.
// ---------------------------------------------------------------------------

module bch_encoder #(
  parameter int unsigned K = 64,         // data bits
  parameter int unsigned R = 14,         // parity bits = deg g
  // Generator polynomial g(x), degree R (bit R set). Bit i is the coefficient
  // of x^i. Defaults to all-zero so an unparameterized instance fails loudly.
  parameter logic [R:0]  G = '0
) (
  input  logic [K-1:0]       data_i,
  output logic [R-1:0]       parity_o,   // r(x) = m(x)*x^R mod g(x)
  output logic [K+R-1:0]     code_o      // {data, parity} -- what you store
);

  localparam int unsigned N = K + R;

  // x^e mod g(x), as an R-bit vector (degree < R). Pure elaboration-time
  // arithmetic: multiply by x (shift) e times, reducing by g whenever the x^R
  // term appears. Since g = x^R + low(g), x^R is congruent to low(g) = G[R-1:0].
  function automatic logic [R-1:0] xpow_mod_g(input int unsigned e);
    logic [R-1:0] r;
    logic         carry;
    r = '0;
    r[0] = 1'b1;                           // x^0 = 1
    for (int unsigned s = 0; s < e; s++) begin
      carry = r[R-1];
      r = r << 1;                          // width R discards the x^R bit
      if (carry) r = r ^ G[R-1:0];         // reduce mod g
    end
    return r;
  endfunction

  // ROW_MASK[i] selects the data bits that feed parity bit i:
  // bit j is set iff ( x^(R+j) mod g ) has bit i set.
  typedef logic [R-1:0][K-1:0] row_mask_t;

  function automatic row_mask_t build_row_masks();
    row_mask_t    m;
    logic [R-1:0] contrib;
    for (int unsigned i = 0; i < R; i++) m[i] = '0;
    for (int unsigned j = 0; j < K; j++) begin
      contrib = xpow_mod_g(R + j);
      for (int unsigned i = 0; i < R; i++) m[i][j] = contrib[i];
    end
    return m;
  endfunction

  localparam row_mask_t ROW_MASK = build_row_masks();

  // parity[i] = XOR-reduce( data AND row-mask i ). The mask is constant, so
  // synthesis drops the AND and leaves an XOR tree over the selected data bits.
  for (genvar i = 0; i < int'(R); i++) begin : g_parity
    assign parity_o[i] = ^(data_i & ROW_MASK[i]);
  end

  assign code_o = {data_i, parity_o};      // data in high bits, parity low

endmodule : bch_encoder
