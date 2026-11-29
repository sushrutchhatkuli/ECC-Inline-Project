// ---------------------------------------------------------------------------
// tb_bch_enc.sv -- Phase 3c testbench: the parallel BCH encoder
//
// Checks rtl/bch_encoder.sv for both configurations, t=2 (BCH(78,64)) and
// t=4 (BCH(92,64)), three ways:
//
//   1. GOLDEN VECTORS from model/bch.py (via model/gen_bch_rtl.py). The Python
//      model is the source of truth; the RTL must reproduce its codewords.
//   2. An INDEPENDENT in-TB reference, computed by GF(2) long division
//      (data*x^R mod g). This is a genuinely different formulation from the
//      encoder, which uses precomputed x^(R+j)-mod-g contributions unrolled
//      into XOR trees. Two formulations agreeing rules out a shared bug.
//   3. Structural properties: systematic layout and GF(2)-linearity.
//
// The encoder is combinational, so stimulus is applied and the output sampled
// after a settle delay; there is no clock.
// ---------------------------------------------------------------------------

`timescale 1ns/1ps

module tb_bch_enc;

  import ecc_bch_pkg::*;

  // -- DUTs -----------------------------------------------------------------
  logic [BCH2_K-1:0] d2;
  logic [BCH2_R-1:0] p2;
  logic [BCH2_N-1:0] c2;
  bch_encoder #(.K(BCH2_K), .R(BCH2_R), .G(BCH2_G)) enc2
    (.data_i(d2), .parity_o(p2), .code_o(c2));

  logic [BCH4_K-1:0] d4;
  logic [BCH4_R-1:0] p4;
  logic [BCH4_N-1:0] c4;
  bch_encoder #(.K(BCH4_K), .R(BCH4_R), .G(BCH4_G)) enc4
    (.data_i(d4), .parity_o(p4), .code_o(c4));

  // -- scoreboard -----------------------------------------------------------
  int unsigned checks_run = 0, checks_fail = 0;

  function automatic void note_fail(string msg);
    checks_fail++;
    $display("    FAIL: %s", msg);
  endfunction

  function automatic void expect_code(string what, logic [127:0] got,
                                      logic [127:0] exp);
    checks_run++;
    if (got !== exp)
      note_fail($sformatf("%s: got 0x%032h expected 0x%032h", what, got, exp));
  endfunction

  // -- independent reference: GF(2) long division --------------------------
  // r(x) = data(x) * x^R mod g(x), returned as the full N-bit codeword
  // {data, parity}. G is passed zero-extended to 29 bits (covers both codes).
  function automatic logic [127:0] ref_code(input logic [63:0] data,
                                            input int unsigned R,
                                            input logic [28:0] G);
    logic [127:0] acc;
    logic [127:0] gx;
    acc = ({64'b0, data}) << R;              // dividend = data * x^R
    gx  = {99'b0, G};
    for (int p = 127; p >= int'(R); p--) begin
      if (acc[p]) acc ^= (gx << (p - int'(R)));
    end
    // acc now holds the remainder (deg < R) in its low bits
    return (({64'b0, data}) << R) | acc;
  endfunction

  // -- golden-vector replay -------------------------------------------------
  // Returns the number of vectors applied. `which` selects the DUT (2 or 4).
  task automatic replay(input string fname, input int unsigned which,
                        output int unsigned applied);
    int          fd, rc, got;
    string       line;
    logic [63:0]  data64;
    logic [127:0] codeexp;
    applied = 0;
    fd = $fopen(fname, "r");
    if (fd == 0) begin
      note_fail($sformatf("cannot open vector file %s", fname));
      return;
    end
    forever begin
      rc = $fgets(line, fd);
      if (rc <= 0) break;
      if (line.len() < 2) continue;
      if (line[0] == "/") continue;                 // comment line
      got = $sscanf(line, "%h %h", data64, codeexp);
      if (got != 2) continue;
      if (which == 2) begin
        d2 = data64[BCH2_K-1:0]; #1;
        expect_code("t2 vec", {{50{1'b0}}, c2}, codeexp);
        expect_code("t2 vec vs ref", {{50{1'b0}}, c2},
                    ref_code(data64, BCH2_R, BCH2_G) & ((128'h1 << BCH2_N) - 1));
      end else begin
        d4 = data64[BCH4_K-1:0]; #1;
        expect_code("t4 vec", {{36{1'b0}}, c4}, codeexp);
        expect_code("t4 vec vs ref", {{36{1'b0}}, c4},
                    ref_code(data64, BCH4_R, BCH4_G) & ((128'h1 << BCH4_N) - 1));
      end
      applied++;
    end
    $fclose(fd);
  endtask

  // -- directed structural checks ------------------------------------------
  task automatic structural_t2(input logic [63:0] data);
    d2 = data[BCH2_K-1:0]; #1;
    checks_run++;
    if (c2[BCH2_N-1 : BCH2_R] !== d2)
      note_fail($sformatf("t2 systematic: data not in high bits for 0x%016h", data));
    checks_run++;
    if (c2[BCH2_R-1:0] !== p2)
      note_fail("t2 systematic: low bits not equal to parity_o");
  endtask

  task automatic structural_t4(input logic [63:0] data);
    d4 = data[BCH4_K-1:0]; #1;
    checks_run++;
    if (c4[BCH4_N-1 : BCH4_R] !== d4)
      note_fail($sformatf("t4 systematic: data not in high bits for 0x%016h", data));
    checks_run++;
    if (c4[BCH4_R-1:0] !== p4)
      note_fail("t4 systematic: low bits not equal to parity_o");
  endtask

  // GF(2)-linearity: encode(a^b) == encode(a) ^ encode(b).
  task automatic linearity();
    logic [63:0] a, b;
    logic [BCH2_N-1:0] ca2, cb2, cab2;
    logic [BCH4_N-1:0] ca4, cb4, cab4;
    for (int unsigned k = 0; k < 2000; k++) begin
      a = {$urandom, $urandom};
      b = {$urandom, $urandom};
      d2 = a[BCH2_K-1:0]; #1; ca2 = c2;
      d2 = b[BCH2_K-1:0]; #1; cb2 = c2;
      d2 = (a ^ b);        #1; cab2 = c2;
      checks_run++;
      if (cab2 !== (ca2 ^ cb2)) note_fail("t2 linearity violated");
      d4 = a[BCH4_K-1:0]; #1; ca4 = c4;
      d4 = b[BCH4_K-1:0]; #1; cb4 = c4;
      d4 = (a ^ b);        #1; cab4 = c4;
      checks_run++;
      if (cab4 !== (ca4 ^ cb4)) note_fail("t4 linearity violated");
    end
  endtask

  int unsigned n2, n4;

  initial begin
    d2 = '0; d4 = '0;
    $display("======================================================================");
    $display("tb_bch_enc -- Phase 3c: parallel BCH encoder (t=2 and t=4)");
    $display("======================================================================");

    // 1. golden vectors + independent reference
    $display("\n1. Golden-model vectors and independent long-division reference");
    replay("bch_t2_vectors.txt", 2, n2);
    replay("bch_t4_vectors.txt", 4, n4);
    $display("    replayed t2: %0d vectors, t4: %0d vectors", n2, n4);

    // 2. systematic layout: every single-bit data word + corners + random
    $display("\n2. Systematic layout (data in high bits, parity in low)");
    for (int unsigned j = 0; j < 64; j++) begin
      structural_t2(64'h1 << j);
      structural_t4(64'h1 << j);
    end
    structural_t2(64'h0);                 structural_t4(64'h0);
    structural_t2({64{1'b1}});            structural_t4({64{1'b1}});
    for (int unsigned k = 0; k < 2000; k++) begin
      logic [63:0] rd = {$urandom, $urandom};
      structural_t2(rd);                  structural_t4(rd);
    end

    // 3. linearity
    $display("\n3. GF(2)-linearity: encode(a^b) == encode(a) ^ encode(b)");
    linearity();

    // -- summary ------------------------------------------------------------
    $display("\n======================================================================");
    $display("SUMMARY");
    $display("  directed checks : %0d run, %0d failed", checks_run, checks_fail);
    $display("======================================================================");
    if (checks_fail != 0) begin
      $display("*** TEST FAILED ***");
      $fatal(1, "tb_bch_enc FAILED");
    end
    $display("*** ALL TESTS PASSED ***");
    $finish;
  end

endmodule : tb_bch_enc
