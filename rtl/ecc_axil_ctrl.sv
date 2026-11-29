// ---------------------------------------------------------------------------
// ecc_axil_ctrl.sv -- AXI4-Lite ECC controller
//
// PHASE 2d SCOPE: AXI4-Lite front end, register file, codeword RAM, the full
// ECC datapath, and software-visible error injection.
//
//   2b built: the bus interface, address decode and every register.
//   2c added: the 72-bit codeword RAM, the Phase 1 encoder/decoder, the
//             read path, the read-modify-write path, the staged full-word
//             write, and wired the real error events into the counters,
//             sticky status, last-error capture and interrupt that 2b had
//             already built around tied-off stubs.
//   2d adds:  the INJ_* injection engine -- a RAW read-XOR-write that forges
//             errors into stored codewords without going through the encoder
//             and without disturbing the counters or last-error state.
//
// ===========================================================================
// THE DATAPATH
// ===========================================================================
//
// Reads (2 cycles):
//     D_IDLE    issue RAM read at the word index
//     D_DECODE  RAM data valid -> decode (combinational) -> return the
//               addressed 32-bit half, report CE/UE
//
// Partial writes (3 cycles) -- a READ-MODIFY-WRITE:
//     D_IDLE    issue RAM read
//     D_DECODE  RAM data valid -> decode -> capture the corrected 64-bit word
//               (or ABORT here if the decode was uncorrectable)
//     D_ENCODE  merge the new bytes under WSTRB -> encode -> issue RAM write
//
// Why a write needs a read at all: the check bits are computed over all 64
// data bits at once, which is what gives d_min = 4. There is no such thing as
// "the check bits for the low half", so changing 32 bits means recomputing the
// whole codeword, which means knowing the other 32 bits first. This is not an
// artifact of this design -- it is exactly why ECC DRAM has a partial-write
// penalty, and it is measurable from software here as the 3-cycle write
// against the 2-cycle read.
//
// Why decode and encode sit in SEPARATE cycles: putting both in one cycle
// would work functionally and save a cycle, but the critical path would become
// RAM -> decoder -> merge -> encoder -> RAM, i.e. the sum of two parity-tree
// traversals. Splitting them makes the path max(decode, encode) instead of
// decode + encode, which is the right trade when Phase 2f has to report Fmax.
//
// ===========================================================================
// THE TWO DANGEROUS CORNERS
// ===========================================================================
//
// 1. RMW OVER CORRUPT DATA. If the decode in D_DECODE is uncorrectable, the
//    recovered 64 bits are wrong. Encoding them would produce a VALID codeword
//    containing garbage -- a clean syndrome over bad data, forever. That turns
//    a detected fault into permanent silent corruption, the one outcome a
//    memory system must never produce. So the write is ABORTED: the RAM is not
//    touched, UE_COUNT increments, and BRESP returns SLVERR.
//
// 2. WHAT THAT LEAVES UNWRITABLE. Because every data-window write is an RMW
//    (a 32-bit bus cannot carry 64 bits in one transaction), rule 1 on its own
//    would make an uncorrectable word PERMANENTLY unwritable -- every attempt
//    to overwrite it would abort on the very error being overwritten.
//
//    Hence the STAGED FULL-WORD WRITE: software loads WDATA_LO and WDATA_HI,
//    then writes a word index to WR_COMMIT. That encodes all 64 staged bits
//    and stores the codeword with NO read, so it always succeeds. It is the
//    only way to recover a word that has gone uncorrectable, and the only way
//    to write a word without paying the RMW penalty.
//
//    (The Phase 2a specification got this wrong -- it claimed a "full-width
//    64-bit write" needed no read, which is impossible on a 32-bit bus. The
//    staged path is the fix; see docs/phase2_register_map.md section 3.)
//
// CORR_EN interacts with this. It gates whether the READ DATA PATH returns
// corrected or raw bytes, for detect-only operation and for Phase 5's raw-vs-
// corrected error-rate curves. It deliberately does NOT gate the RMW, which
// always merges into CORRECTED data -- re-encoding raw data with a known
// correctable error in it would write that error back permanently.
// ---------------------------------------------------------------------------

module ecc_axil_ctrl #(
  parameter int unsigned ADDR_W    = 12,   // 4 KB aperture
  parameter int unsigned DATA_W    = 32,   // AXI4-Lite data width
  parameter int unsigned MEM_DEPTH = 256   // protected 64-bit words
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // -- AXI4-Lite slave port -------------------------------------------------
  input  logic [ADDR_W-1:0]     s_axi_awaddr,
  input  logic [2:0]            s_axi_awprot,
  input  logic                  s_axi_awvalid,
  output logic                  s_axi_awready,
  input  logic [DATA_W-1:0]     s_axi_wdata,
  input  logic [DATA_W/8-1:0]   s_axi_wstrb,
  input  logic                  s_axi_wvalid,
  output logic                  s_axi_wready,
  output logic [1:0]            s_axi_bresp,
  output logic                  s_axi_bvalid,
  input  logic                  s_axi_bready,
  input  logic [ADDR_W-1:0]     s_axi_araddr,
  input  logic [2:0]            s_axi_arprot,
  input  logic                  s_axi_arvalid,
  output logic                  s_axi_arready,
  output logic [DATA_W-1:0]     s_axi_rdata,
  output logic [1:0]            s_axi_rresp,
  output logic                  s_axi_rvalid,
  input  logic                  s_axi_rready,

  // -- interrupt ------------------------------------------------------------
  output logic                  irq_o
);

  import ecc_hsiao_pkg::*;

  localparam int unsigned ECC_DW    = ECC_DATA_W;   // 64
  localparam int unsigned ECC_CW    = ECC_CODE_W;   // 72
  localparam int unsigned ADDR_BITS = $clog2(MEM_DEPTH);

  // -- identity -------------------------------------------------------------
  // Read first by software to confirm it is talking to this IP, and which
  // revision, before touching anything else.
  localparam logic [31:0] ID_VALUE = 32'hECC0_0200;

  // -- register offsets, as word indices (byte offset / 4) ------------------
  localparam logic [5:0] R_ID           = 6'h00;  // 0x00
  localparam logic [5:0] R_CTRL         = 6'h01;  // 0x04
  localparam logic [5:0] R_STATUS       = 6'h02;  // 0x08
  localparam logic [5:0] R_CE_COUNT     = 6'h03;  // 0x0C
  localparam logic [5:0] R_UE_COUNT     = 6'h04;  // 0x10
  localparam logic [5:0] R_ERR_ADDR     = 6'h05;  // 0x14
  localparam logic [5:0] R_ERR_SYND     = 6'h06;  // 0x18
  localparam logic [5:0] R_IRQ_EN       = 6'h07;  // 0x1C
  localparam logic [5:0] R_IRQ_STATUS   = 6'h08;  // 0x20
  localparam logic [5:0] R_INJ_ADDR     = 6'h09;  // 0x24
  localparam logic [5:0] R_INJ_MASK_LO  = 6'h0A;  // 0x28
  localparam logic [5:0] R_INJ_MASK_HI  = 6'h0B;  // 0x2C
  localparam logic [5:0] R_INJ_MASK_CHK = 6'h0C;  // 0x30
  localparam logic [5:0] R_INJ_CTRL     = 6'h0D;  // 0x34
  localparam logic [5:0] R_WDATA_LO     = 6'h0E;  // 0x38
  localparam logic [5:0] R_WDATA_HI     = 6'h0F;  // 0x3C
  localparam logic [5:0] R_WR_COMMIT    = 6'h10;  // 0x40
  localparam logic [5:0] R_LAST         = R_WR_COMMIT;

  localparam int unsigned IRQ_W = 3;

  // -- AXI front end --------------------------------------------------------
  logic                  req_valid, req_write, req_done, req_err;
  logic [ADDR_W-1:0]     req_addr;
  logic [DATA_W-1:0]     req_wdata, req_rdata;
  logic [DATA_W/8-1:0]   req_wstrb;

  axil_slave #(
    .ADDR_W (ADDR_W),
    .DATA_W (DATA_W)
  ) u_axil (
    .clk           (clk),
    .rst_n         (rst_n),
    .s_axi_awaddr  (s_axi_awaddr),
    .s_axi_awprot  (s_axi_awprot),
    .s_axi_awvalid (s_axi_awvalid),
    .s_axi_awready (s_axi_awready),
    .s_axi_wdata   (s_axi_wdata),
    .s_axi_wstrb   (s_axi_wstrb),
    .s_axi_wvalid  (s_axi_wvalid),
    .s_axi_wready  (s_axi_wready),
    .s_axi_bresp   (s_axi_bresp),
    .s_axi_bvalid  (s_axi_bvalid),
    .s_axi_bready  (s_axi_bready),
    .s_axi_araddr  (s_axi_araddr),
    .s_axi_arprot  (s_axi_arprot),
    .s_axi_arvalid (s_axi_arvalid),
    .s_axi_arready (s_axi_arready),
    .s_axi_rdata   (s_axi_rdata),
    .s_axi_rresp   (s_axi_rresp),
    .s_axi_rvalid  (s_axi_rvalid),
    .s_axi_rready  (s_axi_rready),
    .req_valid     (req_valid),
    .req_write     (req_write),
    .req_addr      (req_addr),
    .req_wdata     (req_wdata),
    .req_wstrb     (req_wstrb),
    .req_done      (req_done),
    .req_rdata     (req_rdata),
    .req_err       (req_err)
  );

  // -- address decode -------------------------------------------------------
  // 0x000-0x0FF registers, 0x100-0x7FF reserved, 0x800-0xFFF data window.
  // addr[1:0] is ignored: AXI4-Lite byte lanes are expressed through WSTRB,
  // not through the low address bits.
  wire               sel_data = req_addr[ADDR_W-1];
  wire               sel_reg  = !req_addr[ADDR_W-1] && (req_addr[10:8] == 3'b000);
  wire [5:0]         reg_idx  = req_addr[7:2];
  wire               reg_bad  = sel_reg && (reg_idx > R_LAST);
  wire               rsvd     = (!sel_data && !sel_reg) || reg_bad;

  // Word index and half select inside the data window. req_addr is held stable
  // by axil_slave for the whole transaction, so none of this needs latching.
  wire [ADDR_W-2:0]     data_off = req_addr[ADDR_W-2:0];
  wire [ADDR_BITS-1:0]  word_idx = req_addr[3 +: ADDR_BITS];
  wire                  half     = req_addr[2];
  // Compare the byte offset rather than slicing the unused high bits, so this
  // still works when MEM_DEPTH does not fill the window.
  wire                  data_oor = (data_off >= (ADDR_W-1)'(MEM_DEPTH * 8));

  // -- control / status storage ---------------------------------------------
  logic              ctrl_en;        // CTRL[0]
  logic              ctrl_corr_en;   // CTRL[1]
  logic              clr_cnt;        // CTRL[2], write-only self-clearing pulse

  logic              ce_sticky, ue_sticky;
  logic [31:0]       ce_count, ue_count;
  logic [31:0]       err_addr_q;
  logic [7:0]        err_synd_q;
  logic [7:0]        err_pos_q;
  logic              err_unc_q;

  logic [IRQ_W-1:0]  irq_en, irq_status;

  logic [31:0]       inj_addr, inj_mask_lo, inj_mask_hi;
  logic [7:0]        inj_mask_chk;
  logic [31:0]       wdata_lo, wdata_hi;

  // -- codeword RAM ---------------------------------------------------------
  logic                 ram_en, ram_we;
  logic [ADDR_BITS-1:0] ram_addr;
  logic [ECC_CW-1:0]    ram_wdata, ram_rdata;

  ecc_ram #(
    .WIDTH (ECC_CW),
    .DEPTH (MEM_DEPTH)
  ) u_ram (
    .clk   (clk),
    .en    (ram_en),
    .we    (ram_we),
    .addr  (ram_addr),
    .wdata (ram_wdata),
    .rdata (ram_rdata)
  );

  // -- ECC core (Phase 1, verified exhaustively) ----------------------------
  logic [ECC_DW-1:0] dec_data;
  logic [ECC_CHK_W-1:0] dec_synd;
  logic              dec_det, dec_ce, dec_ue;
  logic [ECC_CW-1:0] dec_pos_vec;

  secded_decoder u_dec (
    .code_i              (ram_rdata),
    .data_o              (dec_data),
    .syndrome_o          (dec_synd),
    .err_detected_o      (dec_det),
    .err_corrected_o     (dec_ce),
    .err_uncorrectable_o (dec_ue),
    .err_pos_o           (dec_pos_vec)
  );

  logic [ECC_DW-1:0] enc_data_in;
  logic [ECC_CW-1:0] enc_code_out;

  secded_encoder u_enc (
    .data_i (enc_data_in),
    .chk_o  (),
    .code_o (enc_code_out)
  );

  // One-hot corrected position -> bit index, for ERR_SYND[15:8]. Only feeds a
  // reporting register, never the data path, so the priority encoder it infers
  // is off the critical path.
  function automatic logic [7:0] onehot_to_idx(input logic [ECC_CW-1:0] v);
    logic [7:0] idx;
    idx = 8'hFF;
    for (int unsigned i = 0; i < ECC_CW; i++) begin
      if (v[i] && (idx == 8'hFF)) idx = i[7:0];
    end
    return idx;
  endfunction

  // -- datapath FSM ---------------------------------------------------------
  typedef enum logic [2:0] {
    D_IDLE,    // ready; a data access issues its RAM read from here
    D_DECODE,  // RAM data valid, decoder output valid
    D_ENCODE,  // merged word being encoded and written back
    D_INJECT   // RAM data valid; raw mask XORed in and written straight back
  } dstate_e;

  dstate_e dstate;

  logic [ECC_DW-1:0] rmw_base_q;   // corrected 64-bit word captured in D_DECODE

  // A data access that is actually allowed to reach the RAM.
  wire data_refuse = sel_data && (!ctrl_en || data_oor);
  wire data_go     = req_valid && sel_data && !data_refuse;
  wire data_start  = data_go && (dstate == D_IDLE);

  // Staged full-word write: a register write to WR_COMMIT. The word index is
  // the value written.
  wire reg_wr        = req_valid && req_write && sel_reg && !reg_bad;
  wire commit_req    = reg_wr && (reg_idx == R_WR_COMMIT);
  wire commit_oor    = commit_req && (req_wdata >= MEM_DEPTH);
  wire commit_go     = commit_req && !commit_oor && ctrl_en;

  // Software-visible error injection. A write of 1 to INJ_CTRL[0] reads the
  // codeword at INJ_ADDR, XORs the 72-bit mask {CHK,HI,LO} straight into it,
  // and writes it back -- RAW, bypassing the encoder. Bypassing the encoder is
  // the entire point: injection must be able to forge an ILLEGAL codeword (any
  // syndrome, a double-bit pattern included), which an encode step could never
  // produce. It is a fault-insertion tool, so it touches neither the counters
  // nor the last-error registers; only a genuine decode may move those. It is
  // gated by EN and bounds-checked exactly like WR_COMMIT, so EN=0 still means
  // no bus-driven access reaches the RAM.
  wire inj_trig   = reg_wr && (reg_idx == R_INJ_CTRL)
                           && req_wstrb[0] && req_wdata[0];
  wire inj_oor    = inj_trig && (inj_addr >= MEM_DEPTH);
  wire inj_go     = inj_trig && !inj_oor && ctrl_en;   // injection will run
  wire inj_start  = inj_go && (dstate == D_IDLE);      // launch the RAM read
  wire inj_wr_cyc = (dstate == D_INJECT);              // XOR-and-write cycle
  wire inj_done   = inj_wr_cyc;

  wire [ECC_CW-1:0] inj_mask_vec = {inj_mask_chk, inj_mask_hi, inj_mask_lo};
  wire [ECC_CW-1:0] inj_wdata    = ram_rdata ^ inj_mask_vec;

  // Merge the incoming bytes into the addressed half of the corrected word.
  function automatic logic [31:0] wr_merge(
      input logic [31:0] old_val,
      input logic [31:0] new_val,
      input logic [3:0]  strb);
    logic [31:0] r;
    for (int unsigned i = 0; i < 4; i++) begin
      r[i*8 +: 8] = strb[i] ? new_val[i*8 +: 8] : old_val[i*8 +: 8];
    end
    return r;
  endfunction

  logic [ECC_DW-1:0] merged_word;
  always_comb begin
    merged_word = rmw_base_q;
    if (half) merged_word[63:32] = wr_merge(rmw_base_q[63:32], req_wdata, req_wstrb);
    else      merged_word[31:0]  = wr_merge(rmw_base_q[31:0],  req_wdata, req_wstrb);
  end

  // Encoder input: staged full word on a commit, merged RMW word otherwise.
  assign enc_data_in = commit_go ? {wdata_hi, wdata_lo} : merged_word;

  // RAM port. Only one transaction is ever in flight (the AXI front end is
  // depth 1), so no arbitration is needed between these sources.
  assign ram_en    = data_start || (dstate == D_ENCODE) || commit_go
                   || inj_start || inj_wr_cyc;
  assign ram_we    = (dstate == D_ENCODE) || commit_go || inj_wr_cyc;
  assign ram_addr  = (inj_start || inj_wr_cyc) ? inj_addr[ADDR_BITS-1:0]
                   : commit_go                 ? req_wdata[ADDR_BITS-1:0]
                   :                             word_idx;
  assign ram_wdata = inj_wr_cyc ? inj_wdata : enc_code_out;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      dstate     <= D_IDLE;
      rmw_base_q <= '0;
    end else begin
      case (dstate)
        D_IDLE: begin
          if      (data_start) dstate <= D_DECODE;
          else if (inj_start)  dstate <= D_INJECT;
        end

        D_DECODE: begin
          // Always capture the CORRECTED word: an RMW must never re-encode raw
          // data, or a correctable error would be written back permanently.
          rmw_base_q <= dec_data;
          if (!req_write)     dstate <= D_IDLE;    // read retires here
          else if (dec_ue)    dstate <= D_IDLE;    // RMW aborts here
          else                dstate <= D_ENCODE;
        end

        D_ENCODE: dstate <= D_IDLE;

        D_INJECT: dstate <= D_IDLE;

        default:  dstate <= D_IDLE;
      endcase
    end
  end

  // -- error events ---------------------------------------------------------
  // D_DECODE lasts exactly one cycle per access, so these are single-cycle
  // pulses and the counters cannot double-count. Injection runs through
  // D_IDLE -> D_INJECT, never D_DECODE, so it can never raise these: the
  // counters only ever reflect what the decoder observed on a real access.
  wire                 ce_event = (dstate == D_DECODE) && req_valid && dec_ce;
  wire                 ue_event = (dstate == D_DECODE) && req_valid && dec_ue;
  wire [7:0]           ev_synd  = dec_synd;
  wire [7:0]           ev_pos   = onehot_to_idx(dec_pos_vec);
  wire [31:0]          ev_addr  = {{(32-ADDR_BITS){1'b0}}, word_idx};

  // -- register write helpers -----------------------------------------------
  wire [31:0] merged_ctrl     = wr_merge({29'b0, clr_cnt, ctrl_corr_en, ctrl_en},
                                         req_wdata, req_wstrb);
  wire [31:0] merged_irq_en   = wr_merge({{(32-IRQ_W){1'b0}}, irq_en},
                                         req_wdata, req_wstrb);
  wire [31:0] merged_inj_addr = wr_merge(inj_addr,     req_wdata, req_wstrb);
  wire [31:0] merged_inj_lo   = wr_merge(inj_mask_lo,  req_wdata, req_wstrb);
  wire [31:0] merged_inj_hi   = wr_merge(inj_mask_hi,  req_wdata, req_wstrb);
  wire [31:0] merged_inj_chk  = wr_merge({24'b0, inj_mask_chk},
                                         req_wdata, req_wstrb);
  wire [31:0] merged_wd_lo    = wr_merge(wdata_lo,     req_wdata, req_wstrb);
  wire [31:0] merged_wd_hi    = wr_merge(wdata_hi,     req_wdata, req_wstrb);

  // W1C: a 1 written to a bit clears it. Only lane 0 carries IRQ bits.
  wire [IRQ_W-1:0] irq_w1c = (req_wstrb[0] ? req_wdata[IRQ_W-1:0]
                                           : {IRQ_W{1'b0}});

  // Interrupt set/clear terms, built combinationally so the sequential block
  // stays a plain loop (declarations inside an unnamed begin/end are not
  // portable across simulators).
  //   bit 0 UE     : an uncorrectable error was detected
  //   bit 1 CE     : a correctable error was detected and repaired
  //   bit 2 CE_OVF : the CE counter saturated
  wire [IRQ_W-1:0] irq_set = {
    (ce_event && (ce_count == 32'hFFFF_FFFF)),
    ce_event,
    ue_event
  };
  wire [IRQ_W-1:0] irq_clr =
    (reg_wr && (reg_idx == R_IRQ_STATUS)) ? irq_w1c : {IRQ_W{1'b0}};

  // -- register file --------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ctrl_en      <= 1'b1;        // enabled out of reset: protection is the
      ctrl_corr_en <= 1'b1;        // default, opting out must be deliberate
      clr_cnt      <= 1'b0;
      ce_sticky    <= 1'b0;
      ue_sticky    <= 1'b0;
      ce_count     <= '0;
      ue_count     <= '0;
      err_addr_q   <= '0;
      err_synd_q   <= '0;
      err_pos_q    <= 8'hFF;       // 0xFF = "no position recorded"
      err_unc_q    <= 1'b0;
      irq_en       <= '0;
      irq_status   <= '0;
      inj_addr     <= '0;
      inj_mask_lo  <= '0;
      inj_mask_hi  <= '0;
      inj_mask_chk <= '0;
      wdata_lo     <= '0;
      wdata_hi     <= '0;
    end else begin
      clr_cnt <= 1'b0;             // self-clearing: it is a pulse, not state

      if (reg_wr) begin
        unique case (reg_idx)
          R_CTRL: begin
            ctrl_en      <= merged_ctrl[0];
            ctrl_corr_en <= merged_ctrl[1];
            clr_cnt      <= merged_ctrl[2];
          end
          R_IRQ_EN:       irq_en       <= merged_irq_en[IRQ_W-1:0];
          R_IRQ_STATUS:   ;          // handled below so a set in the same
                                     // cycle is not lost
          R_INJ_ADDR:     inj_addr     <= merged_inj_addr;
          R_INJ_MASK_LO:  inj_mask_lo  <= merged_inj_lo;
          R_INJ_MASK_HI:  inj_mask_hi  <= merged_inj_hi;
          R_INJ_MASK_CHK: inj_mask_chk <= merged_inj_chk[7:0];
          R_INJ_CTRL:     ;          // pure trigger: the injection datapath
                                     // above acts on it; nothing is stored
          R_WDATA_LO:     wdata_lo     <= merged_wd_lo;
          R_WDATA_HI:     wdata_hi     <= merged_wd_hi;
          R_WR_COMMIT:    ;          // acts on the RAM, stores nothing
          default:        ;          // RO registers ignore writes (BRESP OKAY)
        endcase
      end

      // -- interrupt status: set by events, cleared by W1C -------------------
      // Set beats clear. If an event arrives in the same cycle the handler
      // clears the bit, the bit stays set and irq_o stays high, so the event
      // is not lost. Dropping an interrupt is far worse than taking a
      // redundant one.
      for (int unsigned b = 0; b < IRQ_W; b++) begin
        if (irq_set[b])      irq_status[b] <= 1'b1;
        else if (irq_clr[b]) irq_status[b] <= 1'b0;
      end

      // -- counters: saturate, do not wrap -----------------------------------
      // A wrapped counter can read as zero after a storm of errors, which is
      // indistinguishable from a healthy part. Saturation is monotonic and
      // cannot lie in that direction.
      if (clr_cnt) begin
        ce_count  <= '0;
        ue_count  <= '0;
        ce_sticky <= 1'b0;
        ue_sticky <= 1'b0;
      end else begin
        if (ce_event) begin
          ce_sticky <= 1'b1;
          if (ce_count != 32'hFFFF_FFFF) ce_count <= ce_count + 32'd1;
        end
        if (ue_event) begin
          ue_sticky <= 1'b1;
          if (ue_count != 32'hFFFF_FFFF) ue_count <= ue_count + 32'd1;
        end
      end

      // -- last-error capture: UE wins, it is the more serious event ---------
      if (ue_event || ce_event) begin
        err_addr_q <= ev_addr;
        err_synd_q <= ev_synd;
        err_pos_q  <= ue_event ? 8'hFF : ev_pos;
        err_unc_q  <= ue_event;
      end
    end
  end

  // -- read mux -------------------------------------------------------------
  wire busy = (dstate != D_IDLE);

  logic [31:0] reg_rdata;
  always_comb begin
    reg_rdata = '0;
    unique case (reg_idx)
      R_ID:           reg_rdata = ID_VALUE;
      R_CTRL:         reg_rdata = {29'b0, 1'b0, ctrl_corr_en, ctrl_en};
      R_STATUS:       reg_rdata = {29'b0, busy, ue_sticky, ce_sticky};
      R_CE_COUNT:     reg_rdata = ce_count;
      R_UE_COUNT:     reg_rdata = ue_count;
      R_ERR_ADDR:     reg_rdata = err_addr_q;
      R_ERR_SYND:     reg_rdata = {15'b0, err_unc_q, err_pos_q, err_synd_q};
      R_IRQ_EN:       reg_rdata = {{(32-IRQ_W){1'b0}}, irq_en};
      R_IRQ_STATUS:   reg_rdata = {{(32-IRQ_W){1'b0}}, irq_status};
      R_INJ_ADDR:     reg_rdata = inj_addr;
      R_INJ_MASK_LO:  reg_rdata = inj_mask_lo;
      R_INJ_MASK_HI:  reg_rdata = inj_mask_hi;
      R_INJ_MASK_CHK: reg_rdata = {24'b0, inj_mask_chk};
      R_INJ_CTRL:     reg_rdata = '0;             // write-only
      R_WDATA_LO:     reg_rdata = wdata_lo;
      R_WDATA_HI:     reg_rdata = wdata_hi;
      R_WR_COMMIT:    reg_rdata = '0;             // write-only
      default:        reg_rdata = '0;
    endcase
  end

  // Read data path. CORR_EN picks corrected or raw bytes; it gates only this
  // mux, never the RMW (see the header).
  wire [ECC_DW-1:0] rd_word    = ctrl_corr_en ? dec_data : ram_rdata[ECC_DW-1:0];
  wire [31:0]       data_rdata = half ? rd_word[63:32] : rd_word[31:0];

  assign req_rdata = sel_reg ? reg_rdata : data_rdata;

  // -- response ------------------------------------------------------------
  // Register accesses, reserved space and refused data accesses all retire in
  // one cycle. A data access retires out of the datapath FSM: a read in
  // D_DECODE, a write in D_ENCODE, or in D_DECODE if it aborted on a UE.
  wire data_done = ((dstate == D_DECODE) && (!req_write || dec_ue))
                 || (dstate == D_ENCODE);

  // An INJ_CTRL write that actually launches an injection (inj_go) is the one
  // register access that is not single-cycle: it holds until its RAM write-
  // back in D_INJECT. Every other register access -- and an injection refused
  // for being out of range or disabled -- still retires in one cycle.
  assign req_done = req_valid && (rsvd || data_refuse || data_done
                                  || (sel_reg && !inj_go)
                                  || (inj_go && inj_done));

  // SLVERR is raised for:
  //   - reserved address space (a software bug worth flagging)
  //   - a data access while disabled, or past the end of the memory
  //   - a WR_COMMIT whose word index is out of range
  //   - any uncorrectable error, on a read as well as a write. On a read the
  //     uncorrected bytes are still returned in RDATA, so software gets both
  //     the data and the warning that it cannot be trusted; returning OKAY
  //     over known-bad data would be the silent-corruption failure mode.
  // Writes to read-only registers are NOT errors: they are ignored and
  // answered OKAY, the usual convention for a masked field write.
  assign req_err = rsvd || data_refuse || commit_oor
                   || (commit_req && !ctrl_en)
                   || ((dstate == D_DECODE) && dec_ue)
                   || inj_oor
                   || (inj_trig && !ctrl_en);

  // -- interrupt ------------------------------------------------------------
  // Level-sensitive, not a pulse: a pulse can be missed by a slow interrupt
  // controller or lost across a clock-domain crossing, and level semantics
  // make the handler's read-act-clear sequence race-free.
  assign irq_o = |(irq_status & irq_en);

  // -- intentionally unused -------------------------------------------------
  // AWPROT/ARPROT are accepted and ignored: this block has no privilege or
  // security model, so there is nothing to enforce. dec_det is implied by
  // dec_ce | dec_ue, which is asserted inside secded_decoder.
  wire _unused = &{1'b0, s_axi_awprot, s_axi_arprot, dec_det, 1'b0};

endmodule : ecc_axil_ctrl
