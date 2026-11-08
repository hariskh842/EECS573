// -----------------------------------------------------------------------------
// rmsnorm_sram.sv
//
// Simple dual-port (1 write, 1 read) synchronous RAM with a registered read
// port. This is the single point to swap in an SRAM macro later.
//
// Define RMSNORM_SRAM_BLACKBOX for synthesis to keep the memory as a black box
// so area/timing reports focus on the datapath under study.
// -----------------------------------------------------------------------------

`ifdef RMSNORM_SRAM_BLACKBOX

(* blackbox *)
module rmsnorm_sram #(
  parameter int Depth     = 1024,
  parameter int Width     = 16,
  parameter int AddrWidth = $clog2(Depth)
) (
  input  logic                 clk_i,
  input  logic                 we_i,
  input  logic [AddrWidth-1:0] waddr_i,
  input  logic [Width-1:0]     wdata_i,
  input  logic                 re_i,
  input  logic [AddrWidth-1:0] raddr_i,
  output logic [Width-1:0]     rdata_o
);
endmodule : rmsnorm_sram

`else

module rmsnorm_sram #(
  parameter int Depth     = 1024,
  parameter int Width     = 16,
  parameter int AddrWidth = $clog2(Depth)
) (
  input  logic                 clk_i,
  input  logic                 we_i,
  input  logic [AddrWidth-1:0] waddr_i,
  input  logic [Width-1:0]     wdata_i,
  input  logic                 re_i,
  input  logic [AddrWidth-1:0] raddr_i,
  output logic [Width-1:0]     rdata_o
);

  logic [Width-1:0] mem_q [0:Depth-1];

  // No reset on storage (matches real SRAM behaviour).
  always_ff @(posedge clk_i) begin
    if (we_i) begin
      mem_q[waddr_i] <= wdata_i;
    end
    if (re_i) begin
      rdata_o <= mem_q[raddr_i];
    end
  end

endmodule : rmsnorm_sram

`endif
