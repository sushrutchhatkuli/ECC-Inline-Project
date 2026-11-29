// ---------------------------------------------------------------------------
// tb_ecc_inj.sv -- Phase 2d testbench: software-visible error injection and
//                  the counter / status / interrupt campaign
//
// 2c proved the ECC datapath against BACKDOOR corruption (writing the RAM
// through a hierarchical reference) precisely so the injection registers were
// not in its trust path. 2d closes that loop: it drives the INJ_ADDR /
// INJ_MASK_* / INJ_CTRL registers and checks that they produce exactly the
// corruption the backdoor did, that injection NEVER disturbs the error-
// reporting machinery, and that the counters, sticky bits, last-error capture
// and interrupt all behave on the errors injection creates.
//
// WHY INJECTION BYPASSES THE ENCODER, AND WHY THAT IS THE WHOLE POINT
// ------------------------------------------------------------------
// A write through the normal datapath always ends in an ENCODE, so it can only
// ever store a LEGAL codeword. That makes it useless for testing the decoder:
// you could never create a double-bit error, because encode() does not produce
// one. Injection is a raw read-XOR-write straight into the RAM, so it can forge
// any 72-bit pattern -- a single flip, a double flip, a check-bit-only flip,
// an illegal codeword with any syndrome. That is exactly the stimulus the
// detector/corrector has to be tried against.
//
// WHY INJECTION MUST NOT TOUCH THE COUNTERS
// -----------------------------------------
// The counters exist to report what the memory actually suffered, as seen by
// real accesses. If the act of injecting a fault itself counted, software
// could never distinguish "a fault was planted" from "a fault was encountered"
// -- the health telemetry would lie. So injection is silent: it changes the
// stored bits and nothing else. The error only becomes visible, and only then
// gets counted, when a genuine read decodes the corrupted word.
//
// BFM timing is identical to tb_ecc_axil / tb_axil_regs: drive at the negedge,
// decide every handshake from POSEDGE-SAMPLED copies of the DUT outputs.
// ---------------------------------------------------------------------------

`timescale 1ns/1ps

module tb_ecc_inj;

  import ecc_hsiao_pkg::*;

  localparam int unsigned ADDR_W    = 12;
  localparam int unsigned DATA_W    = 32;
  localparam int unsigned MEM_DEPTH = 256;
  localparam time         TCLK      = 10ns;

  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  localparam logic [11:0] A_ID           = 12'h000;
  localparam logic [11:0] A_CTRL         = 12'h004;
  localparam logic [11:0] A_STATUS       = 12'h008;
  localparam logic [11:0] A_CE_COUNT     = 12'h00C;
  localparam logic [11:0] A_UE_COUNT     = 12'h010;
  localparam logic [11:0] A_ERR_ADDR     = 12'h014;
  localparam logic [11:0] A_ERR_SYND     = 12'h018;
  localparam logic [11:0] A_IRQ_EN       = 12'h01C;
  localparam logic [11:0] A_IRQ_STATUS   = 12'h020;
  localparam logic [11:0] A_INJ_ADDR     = 12'h024;
  localparam logic [11:0] A_INJ_MASK_LO  = 12'h028;
  localparam logic [11:0] A_INJ_MASK_HI  = 12'h02C;
  localparam logic [11:0] A_INJ_MASK_CHK = 12'h030;
  localparam logic [11:0] A_INJ_CTRL     = 12'h034;
  localparam logic [11:0] A_WDATA_LO     = 12'h038;
  localparam logic [11:0] A_WDATA_HI     = 12'h03C;
  localparam logic [11:0] A_WR_COMMIT    = 12'h040;
  localparam logic [11:0] A_DATA         = 12'h800;

  // IRQ_STATUS / IRQ_EN bit map (from the RTL): [0] UE, [1] CE, [2] CE_OVF.
  localparam int IRQ_UE   = 0;
  localparam int IRQ_CE   = 1;
  localparam int IRQ_OVF  = 2;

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

  // -- reference encoder (independent column-XOR formulation) ---------------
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
    $display("    FAIL: %s", msg);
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

  // -- protocol assertions (same rules as 2b/2c, kept armed) ----------------
  a_b_hold: assert property (@(posedge clk) disable iff (!rst_n)
    (bvalid && !bready) |=> (bvalid && $stable(bresp)))
    else begin sva_fail++; $error("SVA: BVALID/BRESP not held until BREADY"); end

  a_r_hold: assert property (@(posedge clk) disable iff (!rst_n)
    (rvalid && !rready) |=> (rvalid && $stable(rdata) && $stable(rresp)))
    else begin sva_fail++; $error("SVA: RVALID/RDATA/RRESP not held until RREADY"); end

  a_excl: assert property (@(posedge clk) disable iff (!rst_n)
    !(bvalid && rvalid))
    else begin sva_fail++; $error("SVA: BVALID and RVALID both asserted"); end

  // The RAM is single-port: a write may only be issued from a state that owns
  // the port (encode write-back, staged commit, or the injection write cycle),
  // never from an idle read-launch.
  a_ram_1port: assert property (@(posedge clk) disable iff (!rst_n)
    (dut.ram_en && dut.ram_we) |->
       (dut.dstate == dut.D_ENCODE || dut.commit_go
        || dut.dstate == dut.D_INJECT))
    else begin sva_fail++; $error("SVA: RAM write from an unexpected state"); end

  // An injection must never raise a counter event. ce_event/ue_event are only
  // legal in D_DECODE; the injection path never passes through it, so this is
  // a standing guarantee, checked every cycle.
  a_inj_silent: assert property (@(posedge clk) disable iff (!rst_n)
    (dut.dstate == dut.D_INJECT) |-> (!dut.ce_event && !dut.ue_event))
    else begin sva_fail++; $error("SVA: injection raised a counter event"); end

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

  // -- backdoor (for independent cross-checks of injection) -----------------
  function automatic logic [71:0] ram_peek(input int unsigned idx);
    return dut.u_ram.mem[idx];
  endfunction

  // -- high-level helpers ---------------------------------------------------
  task automatic enable(input logic corr);
    axil_write(A_CTRL, {29'b0, 1'b0, corr, 1'b1}, 4'hF, rsp);   // EN, CORR_EN=corr
  endtask

  task automatic clear_counters();
    axil_write(A_CTRL, 32'h0000_0007, 4'hF, rsp);        // EN, CORR_EN, CLR_CNT
    axil_write(A_IRQ_STATUS, 32'h0000_0007, 4'hF, rsp);  // W1C all pending
  endtask

  // Staged full-word write: encode-and-store a clean codeword, no read.
  task automatic commit_word(input int unsigned idx, input logic [63:0] d);
    wr_ok(A_WDATA_LO, d[31:0]);
    wr_ok(A_WDATA_HI, d[63:32]);
    axil_write(A_WR_COMMIT, 32'(idx), 4'hF, rsp);
    expect_resp($sformatf("WR_COMMIT idx %0d", idx), rsp, RESP_OKAY);
  endtask

  // Load the injection mask registers only (no trigger).
  task automatic set_mask(input int unsigned idx, input logic [71:0] mask);
    wr_ok(A_INJ_ADDR,     32'(idx));
    wr_ok(A_INJ_MASK_LO,  mask[31:0]);
    wr_ok(A_INJ_MASK_HI,  mask[63:32]);
    wr_ok(A_INJ_MASK_CHK, {24'b0, mask[71:64]});
  endtask

  // Set mask + fire INJ_CTRL, returning the trigger's response.
  task automatic inject(input int unsigned idx, input logic [71:0] mask,
                        output logic [1:0] resp);
    set_mask(idx, mask);
    axil_write(A_INJ_CTRL, 32'h0000_0001, 4'hF, resp);
  endtask

  task automatic inject_ok(input int unsigned idx, input logic [71:0] mask);
    inject(idx, mask, rsp);
    expect_resp($sformatf("inject idx %0d", idx), rsp, RESP_OKAY);
  endtask

  // A data read that is expected to succeed, returning the 32-bit half.
  task automatic rd_data(input logic [11:0] a, output logic [31:0] d,
                         output logic [1:0] resp);
    axil_read(a, d, resp);
  endtask

  // -- test sequence --------------------------------------------------------
  string phase = "startup";

  logic [63:0] d0;
  logic [71:0] clean, single, dbl, chkonly;
  int unsigned p;

  initial begin
    bfm_reset();
    $display("======================================================================");
    $display("tb_ecc_inj -- Phase 2d: error injection + counter/status/interrupt");
    $display("======================================================================");

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // ---------------------------------------------------------------- 1
    phase = "1 inject equals backdoor";
    $display("\n 1. Injection is exactly a raw XOR of the mask into the codeword");
    $display("    Commit a clean word, inject a mask, and confirm the stored");
    $display("    codeword is the clean one XOR the mask -- encoder bypassed.");
    begin
      logic [63:0] dv  [4];
      logic [71:0] msk [4];
      dv[0]  = 64'h0123_4567_89AB_CDEF; msk[0] = 72'h00_0000_0000_0000_0001;
      dv[1]  = 64'hFFFF_FFFF_FFFF_FFFF; msk[1] = 72'h01_0000_0000_0000_0000;
      dv[2]  = 64'hDEAD_BEEF_CAFE_F00D; msk[2] = 72'h00_8000_0001_0000_0000;
      dv[3]  = 64'h0000_0000_0000_0000; msk[3] = 72'hFF_FFFF_FFFF_FFFF_FFFF;
      for (int unsigned i = 0; i < 4; i++) begin
        commit_word(30 + i, dv[i]);
        expect_eq72($sformatf("clean store %0d", i),
                    ram_peek(30 + i), expect_code(dv[i]));
        inject_ok(30 + i, msk[i]);
        expect_eq72($sformatf("after inject %0d", i),
                    ram_peek(30 + i), expect_code(dv[i]) ^ msk[i]);
      end
    end

    // ---------------------------------------------------------------- 2
    phase = "2 injection is silent";
    $display("\n 2. Injection does NOT touch counters, sticky, last-error or IRQ");
    $display("    The fault only becomes visible when a real read decodes it.");
    d0     = 64'hA5A5_5A5A_1234_5678;
    clean  = expect_code(d0);
    single = 72'd1 << 7;                 // flip data bit 7
    commit_word(40, d0);
    clear_counters();
    wr_ok(A_IRQ_EN, 32'h0000_0007);      // arm every interrupt source
    inject_ok(40, single);
    // immediately after injection: everything quiet
    axil_read(A_CE_COUNT,   rd, rsp); expect_eq32("CE_COUNT after inject",  rd, 32'd0);
    axil_read(A_UE_COUNT,   rd, rsp); expect_eq32("UE_COUNT after inject",  rd, 32'd0);
    axil_read(A_STATUS,     rd, rsp); expect_eq32("STATUS after inject",    rd, 32'd0);
    axil_read(A_IRQ_STATUS, rd, rsp); expect_eq32("IRQ_STATUS after inject",rd, 32'd0);
    expect_bit("irq low after inject", irq, 1'b0);
    // now read the corrupted word: the CE appears and is counted
    rd_data(dlo(40), rd, rsp);
    expect_resp("CE read resp", rsp, RESP_OKAY);
    expect_eq32("CE read returns corrected data", rd, d0[31:0]);
    axil_read(A_CE_COUNT, rd, rsp); expect_eq32("CE_COUNT after read", rd, 32'd1);
    axil_read(A_STATUS,   rd, rsp); expect_eq32("CE_STICKY after read", rd, 32'h1);
    axil_read(A_ERR_ADDR, rd, rsp); expect_eq32("ERR_ADDR after read", rd, 32'd40);
    axil_read(A_ERR_SYND, rd, rsp);
    expect_eq32("ERR_SYND after read", rd, {15'b0, 1'b0, 8'd7, H_COL[7]});

    // ---------------------------------------------------------------- 3
    phase = "3 reads do not scrub";
    $display("\n 3. A read corrects the RETURNED data but does not rewrite RAM");
    $display("    so the stored word stays corrupt and each read counts again.");
    expect_eq72("RAM still corrupt after CE read", ram_peek(40), clean ^ single);
    clear_counters();
    for (int unsigned k = 0; k < 5; k++) begin
      rd_data(dlo(40), rd, rsp);
      expect_eq32($sformatf("re-read %0d corrected", k), rd, d0[31:0]);
    end
    axil_read(A_CE_COUNT, rd, rsp);
    expect_eq32("5 reads count 5 CEs (per access, not per word)", rd, 32'd5);

    // ---------------------------------------------------------------- 4
    phase = "4 forge illegal codeword";
    $display("\n 4. Injection can forge a DOUBLE-bit error -- impossible via encode");
    $display("    Two flips make an illegal codeword; the decoder must call it");
    $display("    uncorrectable and the read must return SLVERR.");
    commit_word(41, 64'h0F0F_F0F0_AAAA_5555);
    clear_counters();
    dbl = (72'd1 << 3) | (72'd1 << 40);
    inject_ok(41, dbl);
    rd_data(dlo(41), rd, rsp);
    expect_resp("UE read resp", rsp, RESP_SLVERR);
    axil_read(A_UE_COUNT, rd, rsp); expect_eq32("UE_COUNT", rd, 32'd1);
    axil_read(A_CE_COUNT, rd, rsp); expect_eq32("no CE on UE", rd, 32'd0);
    axil_read(A_STATUS,   rd, rsp); expect_eq32("UE_STICKY", rd, 32'h2);
    axil_read(A_ERR_ADDR, rd, rsp); expect_eq32("ERR_ADDR = UE word", rd, 32'd41);
    axil_read(A_ERR_SYND, rd, rsp);
    expect_bit("ERR_SYND[16] uncorrectable", rd[16], 1'b1);
    expect_eq32("ERR_SYND[15:8] = 0xFF on UE", {24'b0, rd[15:8]}, 32'h0000_00FF);

    // ---------------------------------------------------------------- 5
    phase = "5 check-bit-only flip";
    $display("\n 5. A flip in the CHECK bits alone is still a correctable error");
    $display("    The syndrome then equals that check column; position is a");
    $display("    check-bit index (64..71).");
    commit_word(42, 64'hCCCC_3333_5555_AAAA);
    clear_counters();
    chkonly = 72'd1 << 66;               // flip check bit 2 (code bit 66)
    inject_ok(42, chkonly);
    rd_data(dlo(42), rd, rsp);
    expect_resp("check-flip read resp", rsp, RESP_OKAY);
    expect_eq32("check-flip returns clean data", rd, 32'h5555_AAAA);
    axil_read(A_CE_COUNT, rd, rsp); expect_eq32("check-flip counts a CE", rd, 32'd1);
    axil_read(A_ERR_SYND, rd, rsp);
    // code bit 66 is check bit 2; its column is the identity bit, H_COL[66].
    expect_eq32("check-flip syndrome", {24'b0, rd[7:0]}, {24'b0, H_COL[66]});
    expect_eq32("check-flip position = 66", {24'b0, rd[15:8]}, 32'd66);

    // ---------------------------------------------------------------- 6
    phase = "6 injection edge cases";
    $display("\n 6. Injection refusals: out of range, disabled, no-op triggers");
    // a known clean reference word to prove the RAM is untouched on refusal
    commit_word(43, 64'h1111_2222_3333_4444);
    clear_counters();
    // 6a: INJ_ADDR out of range -> SLVERR, RAM untouched, no counters
    inject(300, 72'd1, rsp);
    expect_resp("inject OOR -> SLVERR", rsp, RESP_SLVERR);
    expect_eq72("OOR injection touched no RAM", ram_peek(43),
                expect_code(64'h1111_2222_3333_4444));
    // 6b: injection while disabled -> SLVERR, RAM untouched
    axil_write(A_CTRL, 32'h0000_0000, 4'hF, rsp);     // EN = 0
    inject(43, 72'd1, rsp);
    expect_resp("inject while disabled -> SLVERR", rsp, RESP_SLVERR);
    expect_eq72("disabled injection touched no RAM", ram_peek(43),
                expect_code(64'h1111_2222_3333_4444));
    axil_write(A_CTRL, 32'h0000_0003, 4'hF, rsp);     // EN, CORR_EN back on
    // 6c: INJ_CTRL with bit0 = 0 is not a trigger -> OKAY, RAM untouched
    set_mask(43, 72'hFF_FFFF_FFFF_FFFF_FFFF);
    axil_write(A_INJ_CTRL, 32'h0000_0000, 4'hF, rsp);
    expect_resp("INJ_CTRL bit0=0 -> OKAY", rsp, RESP_OKAY);
    expect_eq72("non-trigger touched no RAM", ram_peek(43),
                expect_code(64'h1111_2222_3333_4444));
    // 6d: zero mask injection is a content no-op (but a legal access)
    inject_ok(43, 72'd0);
    expect_eq72("zero-mask injection is a no-op", ram_peek(43),
                expect_code(64'h1111_2222_3333_4444));
    axil_read(A_CE_COUNT, rd, rsp); expect_eq32("no counts from refusals", rd, 32'd0);
    axil_read(A_UE_COUNT, rd, rsp); expect_eq32("no UE from refusals", rd, 32'd0);

    // ---------------------------------------------------------------- 7
    phase = "7 CE counter campaign";
    $display("\n 7. Counter counts one CE per decoding access, across many words");
    clear_counters();
    for (int unsigned i = 0; i < 16; i++) begin
      commit_word(50 + i, 64'hC0DE_0000 + 64'(i));
      inject_ok(50 + i, 72'd1 << (i % 64));   // one flip, varying position
    end
    for (int unsigned i = 0; i < 16; i++) begin
      rd_data(dlo(50 + i), rd, rsp);
      expect_resp($sformatf("CE sweep read %0d", i), rsp, RESP_OKAY);
    end
    axil_read(A_CE_COUNT, rd, rsp);
    expect_eq32("16 injected single-bit words count 16 CEs", rd, 32'd16);
    axil_read(A_UE_COUNT, rd, rsp);
    expect_eq32("no UEs in the CE sweep", rd, 32'd0);

    // ---------------------------------------------------------------- 8
    phase = "8 UE wins last-error";
    $display("\n 8. When CE and UE both occur, last-error reflects the UE");
    commit_word(70, 64'hABCD_0000_0000_1234);
    commit_word(71, 64'h0000_FACE_0000_0000);
    clear_counters();
    inject_ok(70, 72'd1 << 5);                       // CE at word 70
    inject_ok(71, (72'd1 << 9) | (72'd1 << 33));     // UE at word 71
    rd_data(dlo(70), rd, rsp);                        // CE read first
    expect_resp("CE-then-UE: CE resp", rsp, RESP_OKAY);
    rd_data(dlo(71), rd, rsp);                        // UE read second
    expect_resp("CE-then-UE: UE resp", rsp, RESP_SLVERR);
    axil_read(A_ERR_ADDR, rd, rsp);
    expect_eq32("last-error addr = the UE word", rd, 32'd71);
    axil_read(A_ERR_SYND, rd, rsp);
    expect_bit("last-error is uncorrectable", rd[16], 1'b1);
    axil_read(A_CE_COUNT, rd, rsp); expect_eq32("one CE counted", rd, 32'd1);
    axil_read(A_UE_COUNT, rd, rsp); expect_eq32("one UE counted", rd, 32'd1);

    // ---------------------------------------------------------------- 9
    phase = "9 sticky and CLR_CNT";
    $display("\n 9. Sticky bits latch and CLR_CNT clears counts + sticky");
    axil_read(A_STATUS, rd, rsp);
    expect_eq32("both sticky set", {29'b0, rd[2:0]}, 32'h0000_0003);  // CE|UE, not busy
    clear_counters();
    axil_read(A_STATUS,   rd, rsp); expect_eq32("sticky cleared", rd, 32'h0);
    axil_read(A_CE_COUNT, rd, rsp); expect_eq32("CE cleared", rd, 32'h0);
    axil_read(A_UE_COUNT, rd, rsp); expect_eq32("UE cleared", rd, 32'h0);
    // ERR_ADDR/ERR_SYND deliberately survive CLR_CNT (2c contract): they are
    // last-error registers, valid only while a sticky bit is set.
    axil_read(A_ERR_ADDR, rd, rsp);
    expect_eq32("ERR_ADDR survives CLR_CNT (stale by contract)", rd, 32'd71);

    // ---------------------------------------------------------------- 10
    phase = "10 interrupt mask + level + W1C";
    $display("\n10. Interrupt: masking, level-sensitivity, write-1-to-clear");
    commit_word(80, 64'h5A5A_0000_0000_A5A5);
    clear_counters();
    // mask everything off: a UE still sets IRQ_STATUS but irq stays low
    wr_ok(A_IRQ_EN, 32'h0000_0000);
    inject_ok(80, (72'd1 << 2) | (72'd1 << 50));     // UE
    rd_data(dlo(80), rd, rsp);
    expect_resp("masked UE read resp", rsp, RESP_SLVERR);
    axil_read(A_IRQ_STATUS, rd, rsp);
    expect_bit("UE pending latched", rd[IRQ_UE], 1'b1);
    expect_bit("irq low while masked", irq, 1'b0);
    // enable the UE source: level-sensitive, so irq asserts from the pending bit
    wr_ok(A_IRQ_EN, 32'h0000_0001);
    expect_bit("irq high once unmasked", irq, 1'b1);
    // W1C: clear the pending bit, irq drops (no new event)
    axil_write(A_IRQ_STATUS, 32'h0000_0001, 4'hF, rsp);
    expect_resp("W1C UE", rsp, RESP_OKAY);
    axil_read(A_IRQ_STATUS, rd, rsp);
    expect_bit("UE pending cleared", rd[IRQ_UE], 1'b0);
    expect_bit("irq low after clear", irq, 1'b0);
    // CE interrupt path
    commit_word(81, 64'h0000_1111_2222_3333);
    inject_ok(81, 72'd1 << 11);                      // CE
    wr_ok(A_IRQ_EN, 32'h0000_0002);                  // enable CE only
    rd_data(dlo(81), rd, rsp);
    expect_resp("CE read resp", rsp, RESP_OKAY);
    axil_read(A_IRQ_STATUS, rd, rsp);
    expect_bit("CE pending latched", rd[IRQ_CE], 1'b1);
    expect_bit("irq high on CE", irq, 1'b1);
    axil_write(A_IRQ_STATUS, 32'h0000_0002, 4'hF, rsp);
    expect_bit("irq low after CE clear", irq, 1'b0);

    // ---------------------------------------------------------------- 11
    phase = "11 saturation + CE_OVF (white-box deposit)";
    $display("\n11. Counter saturates, not wraps; CE_OVF fires at the top");
    $display("    WHITE-BOX: 2^32 real events cannot be driven in sim, so the");
    $display("    CE counter is deposited at its maximum, then one more CE is");
    $display("    injected and read. The counter must hold at 0xFFFFFFFF and");
    $display("    the overflow interrupt must fire.");
    commit_word(90, 64'hFEED_FACE_0000_0000);
    clear_counters();
    wr_ok(A_IRQ_EN, 32'h0000_0004);                  // enable CE_OVF
    inject_ok(90, 72'd1 << 1);                       // a CE waiting at word 90
    @(negedge clk);
    dut.ce_count = 32'hFFFF_FFFF;                     // deposit at the max
    rd_data(dlo(90), rd, rsp);                        // one more CE
    expect_resp("overflow CE read resp", rsp, RESP_OKAY);
    axil_read(A_CE_COUNT, rd, rsp);
    expect_eq32("CE_COUNT saturates, does not wrap", rd, 32'hFFFF_FFFF);
    axil_read(A_IRQ_STATUS, rd, rsp);
    expect_bit("CE_OVF pending", rd[IRQ_OVF], 1'b1);
    expect_bit("irq high on overflow", irq, 1'b1);
    axil_write(A_IRQ_STATUS, 32'h0000_0004, 4'hF, rsp);

    // ---------------------------------------------------------------- 12
    phase = "12 ID still readable";
    $display("\n12. Identity register is unaffected by everything above");
    axil_read(A_ID, rd, rsp);
    expect_resp("ID read resp", rsp, RESP_OKAY);
    expect_eq32("ID value", rd, 32'hECC0_0200);

    // -- summary --------------------------------------------------------------
    phase = "done";
    repeat (4) @(posedge clk);
    $display("\n======================================================================");
    $display("SUMMARY");
    $display("  directed checks : %0d run, %0d failed", checks_run, checks_fail);
    $display("  SVA violations  : %0d", sva_fail);
    $display("======================================================================");

    if (checks_fail != 0 || sva_fail != 0) begin
      $display("*** TEST FAILED ***");
      $fatal(1, "tb_ecc_inj FAILED");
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
    $fatal(1, "tb_ecc_inj TIMEOUT");
  end

endmodule : tb_ecc_inj
