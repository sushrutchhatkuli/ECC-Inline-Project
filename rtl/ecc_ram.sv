// ---------------------------------------------------------------------------
// ecc_ram.sv -- codeword storage for the ECC controller
//
// Single-port synchronous RAM, WIDTH bits wide (72 for a Hsiao (72,64)
// codeword) and DEPTH words deep, with one cycle of read latency.
//
// Single port, not dual: the controller's datapath FSM serialises every access
// anyway (the AXI front end is depth 1), so a second port would cost area and
// buy nothing. `en` with `we` writes; `en` without `we` reads.
//
// WHY THE ZERO INITIALISATION MATTERS MORE THAN IT LOOKS
// -----------------------------------------------------
// The initial block is not cosmetic and it is not just for simulation.
//
// Artix-7 block RAM really does come out of configuration zero-filled, and
// Vivado turns this loop into the BRAM's INIT strings, so RTL and hardware
// agree. Without it, XSim would start every word at X: the syndrome would be X,
// the flags would be X, and the first read of an untouched word would look like
// a decoder bug rather than uninitialised memory.
//
// The useful part is what zero *means* here. The code is linear, so the
// all-zeros vector is always a codeword -- encode(0) = 0, check bits included,
// because every parity bit is the XOR of an even number of zeros. A zero-filled
// RAM therefore holds 64-bit zero data with correct check bits in every word.
// Memory comes up clean: reads return 0, the syndrome is 0, and no spurious
// correctable or uncorrectable errors are reported before software has written
// anything. A code without that property would need an explicit initialisation
// pass over the whole array before ECC could be enabled.
// ---------------------------------------------------------------------------

module ecc_ram #(
  parameter int unsigned WIDTH = 72,
  parameter int unsigned DEPTH = 256
) (
  input  logic                        clk,
  input  logic                        en,     // access this cycle
  input  logic                        we,     // 1 = write, 0 = read
  input  logic [$clog2(DEPTH)-1:0]    addr,
  input  logic [WIDTH-1:0]            wdata,
  output logic [WIDTH-1:0]            rdata   // valid one cycle after a read
);

  logic [WIDTH-1:0] mem [DEPTH];

  initial begin
    for (int unsigned i = 0; i < DEPTH; i++) begin
      mem[i] = '0;
    end
  end

  always_ff @(posedge clk) begin
    if (en) begin
      if (we) mem[addr] <= wdata;
      else    rdata     <= mem[addr];
    end
  end

endmodule : ecc_ram
