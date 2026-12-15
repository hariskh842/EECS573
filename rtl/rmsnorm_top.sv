// -----------------------------------------------------------------------------
// rmsnorm_top.sv
//
// RMSNorm accelerator top level.
//
//   Host CPU --APB3--> rmsnorm_csr --cfg--> rmsnorm_core <--AXIS--> data movers
//
// All numeric-format parameters are exposed here for the ablation study. The
// testbench and the C++ golden model receive the same values from the Makefile.
// -----------------------------------------------------------------------------

module rmsnorm_top #(
  parameter int DataWidth    = 16,   // input element width (signed)
  parameter int GammaWidth   = 16,   // gamma width (signed)
  parameter int GammaFrac    = 12,   // gamma fraction bits
  parameter int OutWidth     = 16,   // output element width (signed, saturating)
  parameter int OutFrac      = 10,   // output fraction bits
  parameter int MaxLen       = 1024, // max vector length (row buffer depth)
  parameter int MsFrac       = 16,   // fraction bits kept in mean-square (even)
  parameter int MantFrac     = 14,   // rsqrt normalised mantissa fraction bits
  parameter int YFrac        = 15,   // rsqrt result fraction bits
  parameter int LutAddrWidth = 6,    // rsqrt seed LUT index bits
  parameter int NrIters      = 1,    // Newton-Raphson iterations
  // Design-space axes (see README)
  parameter int RsqrtImpl    = 0,    // 0 LUT+NR, 1 FISR+NR, 2 PWL, 3 bit-serial
  parameter int PwlAddrWidth = 5,    // PWL segment index bits
  parameter int GammaEn      = 1,    // 0 = gamma folded into the next layer
  parameter int Lanes        = 1,    // elements per cycle (power of two)
  parameter int NumBufs      = 1,    // 1 = serialized, 2 = double-buffered rows
  parameter int SqDrop       = 0,    // LSBs dropped before squaring
  // Derived - do not override
  parameter int PAddrWidth   = rmsnorm_pkg::ApbAddrWidth
) (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  // APB3 slave (host CPU)
  input  logic                  psel_i,
  input  logic                  penable_i,
  input  logic                  pwrite_i,
  input  logic [PAddrWidth-1:0] paddr_i,
  input  logic [31:0]           pwdata_i,
  output logic [31:0]           prdata_o,
  output logic                  pready_o,
  output logic                  pslverr_o,
  output logic                  irq_o,

  // Input vector stream
  input  logic                  s_axis_tvalid_i,
  output logic                  s_axis_tready_o,
  input  logic [Lanes*DataWidth-1:0] s_axis_tdata_i,
  input  logic                  s_axis_tlast_i,

  // Output vector stream
  output logic                  m_axis_tvalid_o,
  input  logic                  m_axis_tready_i,
  output logic [Lanes*OutWidth-1:0]  m_axis_tdata_o,
  output logic                  m_axis_tlast_o
);

  localparam int LenWidth  = $clog2(MaxLen + 1);
  localparam int AddrWidth = $clog2(MaxLen);
  localparam int YWidth    = YFrac + 1;

  // Build-configuration words so software can verify what it is talking to.
  localparam logic [31:0] HwParams0 = {8'(MsFrac), 8'(OutFrac), 8'(GammaFrac), 8'(DataWidth)};
  localparam logic [31:0] HwParams1 = {8'(AddrWidth), 8'(NrIters), 8'(LutAddrWidth), 8'(MantFrac)};
  localparam logic [31:0] HwParams2 = {8'd0, 8'(YFrac), 8'(OutWidth), 8'(GammaWidth)};
  localparam logic [31:0] HwParams3 = {3'd0, 1'(GammaEn), 4'(SqDrop), 8'(NumBufs), 8'(Lanes), 8'(RsqrtImpl)};
  localparam logic [31:0] HwParams4 = {24'd0, 8'(PwlAddrWidth)};

  // ---------------------------------------------------------------------------
  // Interconnect
  // ---------------------------------------------------------------------------
  logic                  start;
  logic [LenWidth-1:0]   vec_len;
  logic [31:0]           inv_len;
  logic [31:0]           eps;
  logic [31:0]           num_rows;
  logic [4:0]            stat_stride;
  logic [LenWidth-1:0]   stat_len;
  logic                  gamma_we;
  logic [AddrWidth-1:0]  gamma_waddr;
  logic [GammaWidth-1:0] gamma_wdata;
  logic                  busy;
  logic                  done;
  logic                  err;
  logic [31:0]           cycles;
  logic [YWidth-1:0]     dbg_mant;
  logic [7:0]            dbg_shift;
  logic [31:0]           dbg_rsqrt;

  assign dbg_rsqrt = {8'd0, dbg_shift, 16'(dbg_mant)};

  // ---------------------------------------------------------------------------
  // Register file
  // ---------------------------------------------------------------------------
  rmsnorm_csr #(
    .MaxLen     (MaxLen),
    .GammaWidth (GammaWidth),
    .Lanes      (Lanes),
    .GammaEn    (GammaEn),
    .HwParams0  (HwParams0),
    .HwParams1  (HwParams1),
    .HwParams2  (HwParams2),
    .HwParams3  (HwParams3),
    .HwParams4  (HwParams4)
  ) u_csr (
    .clk_i         (clk_i),
    .rst_ni        (rst_ni),
    .psel_i        (psel_i),
    .penable_i     (penable_i),
    .pwrite_i      (pwrite_i),
    .paddr_i       (paddr_i),
    .pwdata_i      (pwdata_i),
    .prdata_o      (prdata_o),
    .pready_o      (pready_o),
    .pslverr_o     (pslverr_o),
    .irq_o         (irq_o),
    .start_o       (start),
    .vec_len_o     (vec_len),
    .inv_len_o     (inv_len),
    .eps_o         (eps),
    .num_rows_o    (num_rows),
    .stat_stride_o (stat_stride),
    .stat_len_o    (stat_len),
    .gamma_we_o    (gamma_we),
    .gamma_waddr_o (gamma_waddr),
    .gamma_wdata_o (gamma_wdata),
    .busy_i        (busy),
    .done_i        (done),
    .err_i         (err),
    .cycles_i      (cycles),
    .dbg_rsqrt_i   (dbg_rsqrt)
  );

  // ---------------------------------------------------------------------------
  // Datapath
  // ---------------------------------------------------------------------------
  rmsnorm_core #(
    .DataWidth    (DataWidth),
    .GammaWidth   (GammaWidth),
    .GammaFrac    (GammaFrac),
    .OutWidth     (OutWidth),
    .OutFrac      (OutFrac),
    .MaxLen       (MaxLen),
    .MsFrac       (MsFrac),
    .MantFrac     (MantFrac),
    .YFrac        (YFrac),
    .LutAddrWidth (LutAddrWidth),
    .NrIters      (NrIters),
    .RsqrtImpl    (RsqrtImpl),
    .PwlAddrWidth (PwlAddrWidth),
    .Lanes        (Lanes),
    .NumBufs      (NumBufs),
    .GammaEn      (GammaEn),
    .SqDrop       (SqDrop)
  ) u_core (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .start_i         (start),
    .vec_len_i       (vec_len),
    .inv_len_i       (inv_len),
    .eps_i           (eps),
    .num_rows_i      (num_rows),
    .stat_stride_i   (stat_stride),
    .stat_len_i      (stat_len),
    .gamma_we_i      (gamma_we),
    .gamma_waddr_i   (gamma_waddr),
    .gamma_wdata_i   (gamma_wdata),
    .busy_o          (busy),
    .done_o          (done),
    .err_o           (err),
    .cycles_o        (cycles),
    .dbg_mant_o      (dbg_mant),
    .dbg_shift_o     (dbg_shift),
    .s_axis_tvalid_i (s_axis_tvalid_i),
    .s_axis_tready_o (s_axis_tready_o),
    .s_axis_tdata_i  (s_axis_tdata_i),
    .s_axis_tlast_i  (s_axis_tlast_i),
    .m_axis_tvalid_o (m_axis_tvalid_o),
    .m_axis_tready_i (m_axis_tready_i),
    .m_axis_tdata_o  (m_axis_tdata_o),
    .m_axis_tlast_o  (m_axis_tlast_o)
  );

endmodule : rmsnorm_top
