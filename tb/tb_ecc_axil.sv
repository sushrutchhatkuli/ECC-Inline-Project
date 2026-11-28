// ---------------------------------------------------------------------------
// tb_ecc_axil.sv -- Phase 2c testbench: ECC datapath over the AXI4-Lite bus
//
// tb_axil_regs.sv already covers the bus protocol and the register file. This
// testbench covers what 2c added: the codeword RAM, encode-on-write,
// decode-on-read, the read-modify-write path, the staged full-word write, and
// the error counters / status / interrupt now that real events drive them.
//
// HOW ERRORS ARE INJECTED HERE, AND WHY IT IS NOT THE INJECTION REGISTERS
// ----------------------------------------------------------------------
// Corruption is applied by BACKDOOR: writing dut.u_ram.mem[] directly through
// a hierarchical reference. The software-visible injection path (INJ_ADDR /
// INJ_MASK_* / INJ_CTRL) is Phase 2d, and deliberately so -- if this testbench
// used that path, a bug in it could mask a bug in the datapath and the two
// would be verified only against each other. Going around it means the
// datapath is checked against corruption that definitely happened. Phase 2d
// then verifies the register path produces the same effects as the backdoor.
//
// THE REFERENCE MODEL
// -------------------
// A spare secded_encoder instance computes the expected codeword for any data
// value, so "the RAM holds exactly the right 72 bits" is checkable rather than
// assumed. That encoder is the Phase 1 module, itself verified exhaustively
// against the Python golden model, so the chain of trust reaches back to
// model/hsiao.py.
//
// BFM timing follows tb_axil_regs.sv: drive at the negedge, and decide every
// handshake from POSEDGE-SAMPLED copies of the DUT outputs, so the BFM sees
// exactly what the DUT saw at the edge.
// ---------------------------------------------------------------------------

`timescale 1ns/1ps

module tb_ecc_axil;

  import ecc_hsiao_pkg::*;

  localparam int unsigned ADDR_W    = 12;
  localparam int unsigned DATA_W    = 32;
  localparam int unsigned MEM_DEPTH = 256;
  localparam time         TCLK      = 10ns;

  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  localparam logic [11:0] A_CTRL       = 12'h004;
  localparam logic [11:0] A_STATUS     = 12'h008;
  localparam logic [11:0] A_CE_COUNT   = 12'h00C;
  localparam logic [11:0] A_UE_COUNT   = 12'h010;
  localparam logic [11:0] A_ERR_ADDR   = 12'h014;
  localparam logic [11:0] A_ERR_SYND   = 12'h018;
  localparam logic [11:0] A_IRQ_EN     = 12'h01C;
  localparam logic [11:0] A_IRQ_STATUS = 12'h020;
  localparam logic [11:0] A_WDATA_LO   = 12'h038;
  localparam logic [11:0] A_WDATA_HI   = 12'h03C;
  localparam logic [11:0] A_WR_COMMIT  = 12'h040;
  localparam logic [11:0] A_DATA       = 12'h800;

  // byte address of a word's low / high half
  function automatic logic [11:0] dlo(input int unsigned idx);
    return A_DATA + 12'(idx * 8);
  endfunction
  function automatic logic [11:0] dhi(input int unsigned idx);
    return A_DATA + 12'(idx * 8) + 12'd4;
  endfunction

  // -- clock and reset ------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #(TCLK/2) clk = ~clk;

  // -- AXI signals ----------------------------------------------------------
  logic [ADDR_W-1:0]   awaddr;
  logic [2:0]          awprot;
  logic                awvalid, awready;
  logic [DATA_W-1:0]   wdata;
  logic [DATA_W/8-1:0] wstrb;
  logic                wvalid, wready;
  logic [1:0]          bresp;
  logic                bvalid, bready;
  logic [ADDR_W-1:0]   araddr;
  logic [2:0]          arprot;
  logic                arvalid, arready;
  logic [DATA_W-1:0]   rdata;
  logic [1:0]          rresp;
  logic                rvalid, rready;
  logic                irq;

  ecc_axil_ctrl #(
    .ADDR_W    (ADDR_W),
    .DATA_W    (DATA_W),
    .MEM_DEPTH (MEM_DEPTH)
  ) dut (
    .clk           (clk),
    .rst_n         (rst_n),
    .s_axi_awaddr  (awaddr),
    .s_axi_awprot  (awprot),
    .s_axi_awvalid (awvalid),
    .s_axi_awready (awready),
    .s_axi_wdata   (wdata),
    .s_axi_wstrb   (wstrb),
    .s_axi_wvalid  (wvalid),
    .s_axi_wready  (wready),
    .s_axi_bresp   (bresp),
    .s_axi_bvalid  (bvalid),
    .s_axi_bready  (bready),
    .s_axi_araddr  (araddr),
    .s_axi_arprot  (arprot),
    .s_axi_arvalid (arvalid),
    .s_axi_arready (arready),
    .s_axi_rdata   (rdata),
    .s_axi_rresp   (rresp),
    .s_axi_rvalid  (rvalid),
    .s_axi_rready  (rready),
    .irq_o         (irq)
  );

  // -- reference encoder ----------------------------------------------------
  // Independent implementation of the encode, deliberately using a DIFFERENT
  // formulation from the RTL. secded_encoder builds each check bit as an
  // XOR-reduction over a row mask of H (r parity trees). Here the same result
  // is obtained column-wise: a codeword satisfies H.c = 0, and because the
  // check columns form an identity block, that rearranges to
  //
  //     chk = XOR of H column j, over every data bit j that is 1
  //
  // Two formulations agreeing is worth far more than calling the design's own
  // encoder and comparing it with itself. The matrix H_COL is shared, but it
  // is pinned to model/hsiao.py by Phase 1's vector replay, so the chain of
  // trust still reaches the Python golden model.
  function automatic logic [71:0] expect_code(input logic [63:0] d);
    logic [ECC_CHK_W-1:0] chk;
    chk = '0;
    for (int unsigned j = 0; j < ECC_DATA_W; j++) begin
      if (d[j]) chk = chk ^ H_COL[j];
    end
    return {chk, d};
  endfunction

  // -- posedge-sampled DUT outputs ------------------------------------------
  logic        awready_s, wready_s, arready_s;
  logic        bvalid_s,  rvalid_s;
  logic [1:0]  bresp_s,   rresp_s;
  logic [31:0] rdata_s;

  always_ff @(posedge clk) begin
    awready_s <= awready;
    wready_s  <= wready;
    arready_s <= arready;
    bvalid_s  <= bvalid;
    bresp_s   <= bresp;
    rvalid_s  <= rvalid;
    rdata_s   <= rdata;
    rresp_s   <= rresp;
  end

  // -- scoreboard -----------------------------------------------------------
  int unsigned checks_run = 0, checks_fail = 0, sva_fail = 0;

  function automatic void note_fail(string msg);
    checks_fail++;
    if (checks_fail <= 25) $display("    FAIL: %s", msg);
    else if (checks_fail == 26) $display("    ... further failures suppressed");
  endfunction

  function automatic void expect_eq32(string what, logic [31:0] got,
                                      logic [31:0] exp);
    checks_run++;
    if (got !== exp)
      note_fail($sformatf("%s: got 0x%08h expected 0x%08h", what, got, exp));
  endfunction

  function automatic void expect_eq72(string what, logic [71:0] got,
                                      logic [71:0] exp);
    checks_run++;
    if (got !== exp)
      note_fail($sformatf("%s: got 0x%018h expected 0x%018h", what, got, exp));
  endfunction

  function automatic void expect_resp(string what, logic [1:0] got,
                                      logic [1:0] exp);
    checks_run++;
    if (got !== exp)
      note_fail($sformatf("%s: resp got %b expected %b", what, got, exp));
  endfunction

  function automatic void expect_bit(string what, logic got, logic exp);
    checks_run++;
    if (got !== exp)
      note_fail($sformatf("%s: got %b expected %b", what, got, exp));
  endfunction

  // -- protocol assertions (same rules as 2b, kept armed) -------------------
  a_b_hold: assert property (@(posedge clk) disable iff (!rst_n)
    (bvalid && !bready) |=> (bvalid && $stable(bresp)))
    else begin sva_fail++; $error("SVA: BVALID/BRESP not held until BREADY"); end

  a_r_hold: assert property (@(posedge clk) disable iff (!rst_n)
    (rvalid && !rready) |=> (rvalid && $stable(rdata) && $stable(rresp)))
    else begin sva_fail++; $error("SVA: RVALID/RDATA/RRESP not held until RREADY"); end

  a_excl: assert property (@(posedge clk) disable iff (!rst_n)
    !(bvalid && rvalid))
    else begin sva_fail++; $error("SVA: BVALID and RVALID both asserted"); end

  // The RAM must never be written in the same cycle the datapath is reading.
  a_ram_1port: assert property (@(posedge clk) disable iff (!rst_n)
    (dut.ram_en && dut.ram_we) |-> (dut.dstate != dut.D_IDLE || dut.commit_go))
    else begin sva_fail++; $error("SVA: RAM write issued from an unexpected state"); end

  // -- master BFM -----------------------------------------------------------
  task automatic bfm_reset();
    awaddr = '0; awprot = 3'b000; awvalid = 1'b0;
    wdata  = '0; wstrb  = 4'hF;   wvalid  = 1'b0;
    bready = 1'b0;
    araddr = '0; arprot = 3'b000; arvalid = 1'b0;
    rready = 1'b0;
  endtask

  task automatic aw_phase(input logic [11:0] addr);
    @(negedge clk);
    awaddr = addr; awvalid = 1'b1;
    forever begin @(posedge clk); @(negedge clk); if (awready_s) break; end
    awvalid = 1'b0;
  endtask

  task automatic w_phase(input logic [31:0] data, input logic [3:0] strb);
    @(negedge clk);
    wdata = data; wstrb = strb; wvalid = 1'b1;
    forever begin @(posedge clk); @(negedge clk); if (wready_s) break; end
    wvalid = 1'b0;
  endtask

  task automatic ar_phase(input logic [11:0] addr);
    @(negedge clk);
    araddr = addr; arvalid = 1'b1;
    forever begin @(posedge clk); @(negedge clk); if (arready_s) break; end
    arvalid = 1'b0;
  endtask

  task automatic b_phase(output logic [1:0] resp);
    @(negedge clk);
    bready = 1'b1;
    forever begin @(posedge clk); @(negedge clk); if (bvalid_s) break; end
    resp = bresp_s; bready = 1'b0;
  endtask

  task automatic r_phase(output logic [31:0] data, output logic [1:0] resp);
    @(negedge clk);
    rready = 1'b1;
    forever begin @(posedge clk); @(negedge clk); if (rvalid_s) break; end
    data = rdata_s; resp = rresp_s; rready = 1'b0;
  endtask

  task automatic axil_write(input logic [11:0] addr, input logic [31:0] data,
                            input logic [3:0] strb, output logic [1:0] resp);
    logic [1:0] r;
    fork
      aw_phase(addr);
      w_phase(data, strb);
      b_phase(r);
    join
    resp = r;
  endtask

  task automatic axil_read(input logic [11:0] addr, output logic [31:0] data,
                           output logic [1:0] resp);
    logic [31:0] d;
    logic [1:0]  r;
    fork
      ar_phase(addr);
      r_phase(d, r);
    join
    data = d; resp = r;
  endtask

  logic [31:0] rd;
  logic [1:0]  rsp;

  task automatic wr_ok(input logic [11:0] a, input logic [31:0] d);
    axil_write(a, d, 4'hF, rsp);
    expect_resp($sformatf("write 0x%03h", a), rsp, RESP_OKAY);
  endtask

  task automatic rd_check(input logic [11:0] a, input logic [31:0] exp);
    axil_read(a, rd, rsp);
    expect_resp($sformatf("read 0x%03h", a), rsp, RESP_OKAY);
    expect_eq32($sformatf("read 0x%03h", a), rd, exp);
  endtask

  // -- helpers --------------------------------------------------------------
  // Backdoor access to the codeword RAM. See the header for why the datapath
  // is corrupted this way rather than through the injection registers.
  task automatic ram_poke(input int unsigned idx, input logic [71:0] cw);
    dut.u_ram.mem[idx] = cw;
  endtask

  function automatic logic [71:0] ram_peek(input int unsigned idx);
    return dut.u_ram.mem[idx];
  endfunction

  // Staged full-word write: load both halves, then commit. No RAM read, so it
  // always succeeds -- the only way to write a word without the RMW penalty,
  // and the only way to recover one that has gone uncorrectable.
  task automatic commit_word(input int unsigned idx, input logic [63:0] d);
    wr_ok(A_WDATA_LO, d[31:0]);
    wr_ok(A_WDATA_HI, d[63:32]);
    axil_write(A_WR_COMMIT, 32'(idx), 4'hF, rsp);
    expect_resp($sformatf("WR_COMMIT idx %0d", idx), rsp, RESP_OKAY);
  endtask

  task automatic clear_counters();
    axil_write(A_CTRL, 32'h0000_0007, 4'hF, rsp);   // EN, CORR_EN, CLR_CNT
    axil_write(A_IRQ_STATUS, 32'h0000_0007, 4'hF, rsp);
  endtask

  // -- test sequence --------------------------------------------------------
  string phase = "startup";
  int unsigned t0, rd_cycles, wr_cycles, commit_cycles;

  initial begin
    bfm_reset();
    $display("======================================================================");
    $display("tb_ecc_axil -- Phase 2c: ECC datapath over AXI4-Lite");
    $display("======================================================================");

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---------------------------------------------------------------- 1
    phase = "1 zero init";
    $display("\n 1. Zero-initialised memory reads clean");
    $display("    All-zeros is a valid codeword for any linear code, so an");
    $display("    untouched word must read as 0 with NO error reported.");
    for (int unsigned i = 0; i < 8; i++) begin
      rd_check(dlo(i), 32'h0);
      rd_check(dhi(i), 32'h0);
    end
    rd_check(dlo(MEM_DEPTH-1), 32'h0);
    rd_check(dhi(MEM_DEPTH-1), 32'h0);
    rd_check(A_CE_COUNT, 32'h0);
    rd_check(A_UE_COUNT, 32'h0);
    rd_check(A_STATUS,   32'h0);
    expect_bit("irq quiet on clean memory", irq, 1'b0);

    // ---------------------------------------------------------------- 2
    phase = "2 staged full write";
    $display("\n 2. Staged full-word write, and the RAM holds exactly encode(d)");
    commit_word(5, 64'h0123_4567_89AB_CDEF);
    rd_check(dlo(5), 32'h89AB_CDEF);
    rd_check(dhi(5), 32'h0123_4567);
    expect_eq72("RAM[5] == encode(0123456789ABCDEF)",
                ram_peek(5), expect_code(64'h0123_4567_89AB_CDEF));
    commit_word(6, 64'hFFFF_FFFF_FFFF_FFFF);
    expect_eq72("RAM[6] == encode(all ones)",
                ram_peek(6), expect_code(64'hFFFF_FFFF_FFFF_FFFF));
    rd_check(dlo(6), 32'hFFFF_FFFF);
    rd_check(dhi(6), 32'hFFFF_FFFF);
    rd_check(A_CE_COUNT, 32'h0);
    rd_check(A_UE_COUNT, 32'h0);

    // ---------------------------------------------------------------- 3
    phase = "3 RMW halves";
    $display("\n 3. Read-modify-write: each half writable, the other preserved");
    commit_word(10, 64'h0000_0000_0000_0000);
    wr_ok(dlo(10), 32'hAAAA_BBBB);
    rd_check(dlo(10), 32'hAAAA_BBBB);
    rd_check(dhi(10), 32'h0000_0000);
    expect_eq72("RAM[10] after low RMW", ram_peek(10),
                expect_code(64'h0000_0000_AAAA_BBBB));
    wr_ok(dhi(10), 32'hCCCC_DDDD);
    rd_check(dlo(10), 32'hAAAA_BBBB);           // low half survived
    rd_check(dhi(10), 32'hCCCC_DDDD);
    expect_eq72("RAM[10] after high RMW", ram_peek(10),
                expect_code(64'hCCCC_DDDD_AAAA_BBBB));

    // ---------------------------------------------------------------- 4
    phase = "4 RMW byte strobes";
    $display("\n 4. Read-modify-write honours WSTRB at byte granularity");
    commit_word(11, 64'h1122_3344_5566_7788);
    axil_write(dlo(11), 32'hFFFF_FFFF, 4'b0010, rsp);
    expect_resp("byte RMW", rsp, RESP_OKAY);
    rd_check(dlo(11), 32'h5566_FF88);
    rd_check(dhi(11), 32'h1122_3344);
    expect_eq72("RAM[11] after byte RMW", ram_peek(11),
                expect_code(64'h1122_3344_5566_FF88));
    axil_write(dhi(11), 32'h0000_0000, 4'b1000, rsp);
    expect_resp("byte RMW high", rsp, RESP_OKAY);
    rd_check(dhi(11), 32'h0022_3344);
    axil_write(dlo(11), 32'hDEAD_BEEF, 4'b0000, rsp);
    expect_resp("zero-strobe RMW", rsp, RESP_OKAY);
    rd_check(dlo(11), 32'h5566_FF88);           // unchanged

    // ---------------------------------------------------------------- 5
    phase = "5 single-bit correction";
    $display("\n 5. Single-bit errors: EXHAUSTIVE over all 72 codeword bits");
    $display("    Each flip must be corrected, counted once, and reported");
    $display("    with the right syndrome and bit position.");
    begin : sec_loop
      logic [63:0] base;
      logic [71:0] good;
      int unsigned ce_before;
      base = 64'hDEAD_BEEF_CAFE_BABE;
      commit_word(20, base);
      good = ram_peek(20);
      clear_counters();
      for (int unsigned p = 0; p < 72; p++) begin
        ram_poke(20, good ^ (72'd1 << p));
        // the corrected data must come back whole, from both halves
        axil_read(dlo(20), rd, rsp);
        expect_resp($sformatf("CE read lo bit %0d", p), rsp, RESP_OKAY);
        expect_eq32($sformatf("CE corrected lo bit %0d", p), rd, base[31:0]);
        axil_read(dhi(20), rd, rsp);
        expect_resp($sformatf("CE read hi bit %0d", p), rsp, RESP_OKAY);
        expect_eq32($sformatf("CE corrected hi bit %0d", p), rd, base[63:32]);
        // last-error capture: syndrome must be H column p, position must be p
        axil_read(A_ERR_SYND, rd, rsp);
        expect_eq32($sformatf("ERR_SYND bit %0d", p), rd,
                    {15'b0, 1'b0, 8'(p), H_COL[p]});
        axil_read(A_ERR_ADDR, rd, rsp);
        expect_eq32($sformatf("ERR_ADDR bit %0d", p), rd, 32'd20);
      end
      // two reads per position, each raising one CE
      axil_read(A_CE_COUNT, rd, rsp);
      expect_eq32("CE_COUNT after 72 positions x 2 reads", rd, 32'd144);
      axil_read(A_UE_COUNT, rd, rsp);
      expect_eq32("UE_COUNT must stay 0", rd, 32'd0);
      axil_read(A_STATUS, rd, rsp);
      expect_eq32("STATUS CE sticky set, UE clear", rd, 32'h0000_0001);
      ram_poke(20, good);
      ce_before = 0;
      if (ce_before != 0) note_fail("unreachable");
    end

    // ---------------------------------------------------------------- 6
    phase = "6 double-bit detection";
    $display("\n 6. Double-bit errors are flagged uncorrectable, never repaired");
    begin : ded_loop
      logic [63:0] base;
      logic [71:0] good;
      int unsigned pairs;
      base = 64'h0F1E_2D3C_4B5A_6978;
      commit_word(21, base);
      good = ram_peek(21);
      clear_counters();
      pairs = 0;
      // A representative sweep rather than all 2556 pairs: Phase 1 already
      // proved every pair exhaustively at the core level, so what is being
      // checked here is that the CONTROLLER reports and refuses correctly.
      for (int unsigned a = 0; a < 72; a += 7) begin
        for (int unsigned b = a + 1; b < 72; b += 11) begin
          ram_poke(21, good ^ (72'd1 << a) ^ (72'd1 << b));
          axil_read(dlo(21), rd, rsp);
          expect_resp($sformatf("UE read resp %0d,%0d", a, b), rsp, RESP_SLVERR);
          pairs++;
        end
      end
      $display("    swept %0d bit pairs", pairs);
      axil_read(A_UE_COUNT, rd, rsp);
      expect_eq32("UE_COUNT equals the number of UE reads", rd, 32'(pairs));
      axil_read(A_CE_COUNT, rd, rsp);
      expect_eq32("CE_COUNT stays 0 across UEs", rd, 32'd0);
      axil_read(A_STATUS, rd, rsp);
      expect_eq32("STATUS UE sticky set", rd, 32'h0000_0002);
      axil_read(A_ERR_SYND, rd, rsp);
      expect_eq32("ERR_SYND marks uncorrectable, position 0xFF",
                  rd, {15'b0, 1'b1, 8'hFF, rd[7:0]});
    end

    // ---------------------------------------------------------------- 7
    phase = "7 RMW abort on UE";
    $display("\n 7. RMW over an uncorrectable word ABORTS and leaves RAM intact");
    $display("    Re-encoding data recovered from a failed decode would store a");
    $display("    VALID codeword full of garbage -- a detected fault turned");
    $display("    into permanent silent corruption. The write must not happen.");
    begin : abort_test
      logic [63:0] base;
      logic [71:0] good, bad;
      base = 64'h5555_AAAA_5555_AAAA;
      commit_word(22, base);
      good = ram_peek(22);
      bad  = good ^ 72'd1 ^ (72'd1 << 9);        // two flips
      ram_poke(22, bad);
      clear_counters();
      axil_write(dlo(22), 32'hFFFF_FFFF, 4'hF, rsp);
      expect_resp("RMW on UE word returns SLVERR", rsp, RESP_SLVERR);
      expect_eq72("RAM untouched by aborted RMW", ram_peek(22), bad);
      axil_read(A_UE_COUNT, rd, rsp);
      expect_eq32("aborted RMW counted one UE", rd, 32'd1);
      // and a byte-strobed RMW must abort the same way
      axil_write(dhi(22), 32'h0000_0000, 4'b0001, rsp);
      expect_resp("strobed RMW on UE word returns SLVERR", rsp, RESP_SLVERR);
      expect_eq72("RAM still untouched", ram_peek(22), bad);

      // ------------------------------------------------------------- 8
      phase = "8 recovery via staged write";
      $display("\n 8. The staged full-word write RECOVERS an uncorrectable word");
      $display("    It performs no read, so it cannot be blocked by the very");
      $display("    error being overwritten. Without this path, rule 7 would");
      $display("    make a UE word permanently unwritable.");
      commit_word(22, 64'h1234_5678_9ABC_DEF0);
      expect_eq72("RAM[22] rewritten by staged write", ram_peek(22),
                  expect_code(64'h1234_5678_9ABC_DEF0));
      clear_counters();
      rd_check(dlo(22), 32'h9ABC_DEF0);
      rd_check(dhi(22), 32'h1234_5678);
      axil_read(A_UE_COUNT, rd, rsp);
      expect_eq32("word is healthy again", rd, 32'd0);
      // and ordinary RMW works on it once more
      wr_ok(dlo(22), 32'h0000_0001);
      rd_check(dlo(22), 32'h0000_0001);
      rd_check(dhi(22), 32'h1234_5678);
    end

    // ---------------------------------------------------------------- 9
    phase = "9 detect-only mode";
    $display("\n 9. CTRL.CORR_EN=0 detects and counts but returns raw data");
    begin : detect_only
      logic [63:0] base;
      logic [71:0] good;
      base = 64'h0000_0000_0000_0000;
      commit_word(30, base);
      good = ram_peek(30);
      ram_poke(30, good ^ 72'd1);                // flip data bit 0
      clear_counters();
      wr_ok(A_CTRL, 32'h0000_0001);              // EN=1, CORR_EN=0
      axil_read(dlo(30), rd, rsp);
      expect_resp("detect-only read is OKAY", rsp, RESP_OKAY);
      expect_eq32("detect-only returns RAW data", rd, 32'h0000_0001);
      axil_read(A_CE_COUNT, rd, rsp);
      expect_eq32("detect-only still counts the CE", rd, 32'd1);
      // with correction back on, the same word reads clean
      wr_ok(A_CTRL, 32'h0000_0003);
      axil_read(dlo(30), rd, rsp);
      expect_resp("corrected read is OKAY", rsp, RESP_OKAY);
      expect_eq32("correction enabled returns repaired data", rd, 32'h0000_0000);
      // An RMW must ALWAYS merge into corrected data, even in detect-only
      // mode, or it would write the error back permanently.
      wr_ok(A_CTRL, 32'h0000_0001);              // CORR_EN=0 again
      ram_poke(30, good ^ 72'd1);
      wr_ok(dhi(30), 32'hA5A5_A5A5);
      wr_ok(A_CTRL, 32'h0000_0003);
      rd_check(dlo(30), 32'h0000_0000);          // error was NOT written back
      rd_check(dhi(30), 32'hA5A5_A5A5);
    end

    // ---------------------------------------------------------------- 10
    phase = "10 interrupt";
    $display("\n10. Interrupt: level-sensitive, masked by IRQ_EN, W1C to clear");
    begin : irq_test
      logic [63:0] base;
      logic [71:0] good;
      base = 64'hFEDC_BA98_7654_3210;
      commit_word(40, base);
      good = ram_peek(40);
      clear_counters();
      wr_ok(A_IRQ_EN, 32'h0000_0000);            // all masked
      ram_poke(40, good ^ 72'd1 ^ (72'd1 << 3)); // two flips -> UE
      axil_read(dlo(40), rd, rsp);
      expect_resp("UE read", rsp, RESP_SLVERR);
      expect_bit("irq stays low while masked", irq, 1'b0);
      axil_read(A_IRQ_STATUS, rd, rsp);
      expect_eq32("IRQ_STATUS.UE latched even while masked", rd, 32'h0000_0001);
      wr_ok(A_IRQ_EN, 32'h0000_0001);            // unmask UE
      @(negedge clk);
      expect_bit("irq asserts once unmasked", irq, 1'b1);
      axil_write(A_IRQ_STATUS, 32'h0000_0001, 4'hF, rsp);
      @(negedge clk);
      expect_bit("W1C clears irq", irq, 1'b0);
      // CE source, independently
      ram_poke(40, good ^ 72'd1);
      wr_ok(A_IRQ_EN, 32'h0000_0002);            // unmask CE only
      axil_read(dlo(40), rd, rsp);
      expect_resp("CE read is OKAY", rsp, RESP_OKAY);
      @(negedge clk);
      expect_bit("irq asserts on CE", irq, 1'b1);
      axil_write(A_IRQ_STATUS, 32'h0000_0002, 4'hF, rsp);
      @(negedge clk);
      expect_bit("irq clears", irq, 1'b0);
      wr_ok(A_IRQ_EN, 32'h0000_0000);
      ram_poke(40, good);
    end

    // ---------------------------------------------------------------- 11
    phase = "11 enable and bounds";
    $display("\n11. CTRL.EN gating and out-of-range accesses");
    wr_ok(A_CTRL, 32'h0000_0002);                // EN=0
    axil_read(dlo(0), rd, rsp);
    expect_resp("data read while disabled", rsp, RESP_SLVERR);
    axil_write(dlo(0), 32'h1, 4'hF, rsp);
    expect_resp("data write while disabled", rsp, RESP_SLVERR);
    axil_write(A_WR_COMMIT, 32'd0, 4'hF, rsp);
    expect_resp("WR_COMMIT while disabled", rsp, RESP_SLVERR);
    axil_read(A_CTRL, rd, rsp);
    expect_resp("registers stay reachable while disabled", rsp, RESP_OKAY);
    wr_ok(A_CTRL, 32'h0000_0003);                // EN=1
    axil_write(A_WR_COMMIT, 32'd256, 4'hF, rsp);
    expect_resp("WR_COMMIT index past MEM_DEPTH", rsp, RESP_SLVERR);
    axil_write(A_WR_COMMIT, 32'hFFFF_FFFF, 4'hF, rsp);
    expect_resp("WR_COMMIT index 0xFFFFFFFF", rsp, RESP_SLVERR);
    axil_write(A_WR_COMMIT, 32'd255, 4'hF, rsp);
    expect_resp("WR_COMMIT last valid index", rsp, RESP_OKAY);

    // ---------------------------------------------------------------- 12
    phase = "12 full memory sweep";
    $display("\n12. Write and verify every word in the memory");
    // The counters accumulate across the whole run by design -- only CLR_CNT
    // resets them -- and test 10 deliberately left a corrected error behind
    // at word 40. Clear first, so the zero-error check below is a statement
    // about THIS sweep and not about the history of the testbench.
    clear_counters();
    for (int unsigned i = 0; i < MEM_DEPTH; i++) begin
      commit_word(i, {32'hA5A5_0000 + 32'(i), 32'h5A5A_0000 + 32'(i)});
    end
    // Split the check. A staged write never reads, so a correctable error
    // counted here could only come from the write path -- a real bug, and
    // worth separating from anything the read sweep might turn up.
    axil_read(A_CE_COUNT, rd, rsp);
    expect_eq32("no errors from 256 staged writes", rd, 32'd0);
    for (int unsigned i = 0; i < MEM_DEPTH; i++) begin
      rd_check(dlo(i), 32'h5A5A_0000 + 32'(i));
      rd_check(dhi(i), 32'hA5A5_0000 + 32'(i));
    end
    axil_read(A_CE_COUNT, rd, rsp);
    expect_eq32("no errors across a clean sweep", rd, 32'd0);
    if (rd != 0) begin : sweep_diag
      logic [31:0] bad_idx, bad_syn, bad_sts;
      logic [71:0] got_cw, exp_cw;
      // ERR_ADDR/ERR_SYND are LAST-ERROR registers: CLR_CNT does not touch
      // them, and 0 is a legal address, so zeroing them would be ambiguous
      // too. Their contract is that they are meaningful only while the
      // matching sticky bit is set -- so print STATUS alongside, or this
      // diagnostic happily reports an error from several tests ago.
      axil_read(A_STATUS, bad_sts, rsp);
      axil_read(A_ERR_ADDR, bad_idx, rsp);
      axil_read(A_ERR_SYND, bad_syn, rsp);
      got_cw = ram_peek(bad_idx);
      exp_cw = expect_code({32'hA5A5_0000 + bad_idx, 32'h5A5A_0000 + bad_idx});
      $display("    DIAG: STATUS=0x%08h  (CE_STICKY=%b UE_STICKY=%b)",
               bad_sts, bad_sts[0], bad_sts[1]);
      $display("    DIAG: ERR_ADDR=%0d ERR_SYND=0x%08h", bad_idx, bad_syn);
      $display("    DIAG: RAM[%0d] = 0x%018h", bad_idx, got_cw);
      $display("    DIAG: expected = 0x%018h", exp_cw);
      $display("    DIAG: xor      = 0x%018h", got_cw ^ exp_cw);
    end

    // ---------------------------------------------------------------- 13
    phase = "13 latency";
    $display("\n13. Measured latency (AR/AW accepted -> response accepted)");
    clear_counters();
    commit_word(50, 64'h0);
    t0 = $time;
    rd_check(dlo(50), 32'h0);
    rd_cycles = ($time - t0) / TCLK;
    t0 = $time;
    wr_ok(dlo(50), 32'h1234_5678);
    wr_cycles = ($time - t0) / TCLK;
    t0 = $time;
    axil_write(A_WR_COMMIT, 32'd50, 4'hF, rsp);
    commit_cycles = ($time - t0) / TCLK;
    $display("    END-TO-END, as the bus master sees it. These include the");
    $display("    AXI handshake and this BFM's own stepping, which is a fixed");
    $display("    ~3-cycle overhead on every transaction -- they are NOT the");
    $display("    datapath latency. What is attributable to the ECC datapath");
    $display("    is the DIFFERENCES between them, checked exactly below.");
    $display("      data read           : %0d cycles", rd_cycles);
    $display("      data write (RMW)    : %0d cycles", wr_cycles);
    $display("      staged commit write : %0d cycles", commit_cycles);
    // Datapath cost, from the FSM: staged write retires in 1 cycle (encode is
    // combinational from the staging registers, no read); a read costs 1 more
    // for the RAM turnaround (D_IDLE issue + D_DECODE); an RMW costs 1 more
    // again for the separate encode stage (+ D_ENCODE). Asserting the exact
    // deltas pins those costs without the handshake overhead confusing them.
    checks_run++;
    if ((rd_cycles - commit_cycles) != 1)
      note_fail($sformatf("read should cost exactly 1 cycle more than a staged write: read %0d, staged %0d",
                          rd_cycles, commit_cycles));
    checks_run++;
    if ((wr_cycles - rd_cycles) != 1)
      note_fail($sformatf("RMW should cost exactly 1 cycle more than a read: write %0d, read %0d",
                          wr_cycles, rd_cycles));
    $display("    => datapath: staged write 1, read 2, RMW write 3 cycles.");
    $display("    The read-to-write gap IS the ECC partial-write penalty: a");
    $display("    32-bit store cannot update a 64-bit granule without first");
    $display("    reading and decoding it. The staged write skips the read,");
    $display("    which is why it is also the UE recovery path.");

    // -- summary ------------------------------------------------------------
    phase = "done";
    repeat (4) @(posedge clk);
    $display("\n======================================================================");
    $display("SUMMARY");
    $display("  directed checks : %0d run, %0d failed", checks_run, checks_fail);
    $display("  SVA violations  : %0d", sva_fail);
    $display("  latency (end-to-end, incl. handshake): read %0d, RMW write %0d, staged write %0d",
             rd_cycles, wr_cycles, commit_cycles);
    $display("  latency (ECC datapath)               : read 2, RMW write 3, staged write 1");
    $display("======================================================================");

    if (checks_fail != 0 || sva_fail != 0) begin
      $display("*** TEST FAILED ***");
      $fatal(1, "tb_ecc_axil FAILED");
    end
    $display("*** ALL TESTS PASSED ***");
    $finish;
  end

  initial begin
    #40ms;
    $display("\n*** TIMEOUT in phase '%s' ***", phase);
    $display("  aw:%b/%b w:%b/%b b:%b/%b ar:%b/%b r:%b/%b",
             awvalid, awready, wvalid, wready, bvalid, bready,
             arvalid, arready, rvalid, rready);
    $display("  slave state=%0d  datapath state=%0d  req=%b/%b done=%b err=%b",
             dut.u_axil.state, dut.dstate, dut.req_valid, dut.req_write,
             dut.req_done, dut.req_err);
    $fatal(1, "tb_ecc_axil TIMEOUT");
  end

endmodule : tb_ecc_axil
