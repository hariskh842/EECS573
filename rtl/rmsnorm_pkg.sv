// -----------------------------------------------------------------------------
// rmsnorm_pkg.sv
//
// Shared constants for the RMSNorm accelerator: APB register map, bit fields,
// and the identification word. Numeric-format parameters live on the modules
// themselves (see rmsnorm_top.sv) so they can be swept for the ablation study.
// -----------------------------------------------------------------------------

package rmsnorm_pkg;

  // ---------------------------------------------------------------------------
  // Identification
  // ---------------------------------------------------------------------------
  // "RMS" + version byte
  localparam logic [31:0] RmsnormId = 32'h524D_5302;

  // ---------------------------------------------------------------------------
  // APB register map (byte offsets, 32-bit registers, word aligned)
  // ---------------------------------------------------------------------------
  localparam int ApbAddrWidth = 8;

  localparam logic [ApbAddrWidth-1:0] RegCtrl      = 8'h00; // RW  control
  localparam logic [ApbAddrWidth-1:0] RegStatus    = 8'h04; // RO/W1C status
  localparam logic [ApbAddrWidth-1:0] RegVecLen    = 8'h08; // RW  elements per vector N
  localparam logic [ApbAddrWidth-1:0] RegInvLen    = 8'h0C; // RW  1/N, UQ1.31
  localparam logic [ApbAddrWidth-1:0] RegEps       = 8'h10; // RW  epsilon, UQ(32-MsFrac).MsFrac in x^2 units
  localparam logic [ApbAddrWidth-1:0] RegNumRows   = 8'h14; // RW  vectors processed per START
  localparam logic [ApbAddrWidth-1:0] RegGammaIdx  = 8'h18; // RW  gamma write pointer
  localparam logic [ApbAddrWidth-1:0] RegGammaData = 8'h1C; // WO  gamma[idx] = data; idx++
  localparam logic [ApbAddrWidth-1:0] RegCycles    = 8'h20; // RO  cycles of last job
  localparam logic [ApbAddrWidth-1:0] RegDbgRsqrt  = 8'h24; // RO  {shift[15:0], mant[15:0]} of last row
  localparam logic [ApbAddrWidth-1:0] RegHwParams0 = 8'h28; // RO  {MsFrac, OutFrac, GammaFrac, DataWidth}
  localparam logic [ApbAddrWidth-1:0] RegHwParams1 = 8'h2C; // RO  {log2(MaxLen), NrIters, LutAddrWidth, MantFrac}
  localparam logic [ApbAddrWidth-1:0] RegHwParams2 = 8'h30; // RO  {8'h0, YFrac, OutWidth, GammaWidth}
  localparam logic [ApbAddrWidth-1:0] RegId        = 8'h34; // RO  RmsnormId
  localparam logic [ApbAddrWidth-1:0] RegStatCfg   = 8'h38; // RW  [4:0] log2 subsampling stride
  localparam logic [ApbAddrWidth-1:0] RegStatLen   = 8'h3C; // RW  elements used for statistics (0 = all)
  localparam logic [ApbAddrWidth-1:0] RegHwParams3 = 8'h40; // RO  {GammaEn, SqDrop, NumBufs, Lanes, RsqrtImpl}
  localparam logic [ApbAddrWidth-1:0] RegHwParams4 = 8'h44; // RO  {24'h0, PwlAddrWidth}

  // CTRL bits
  localparam int CtrlStartBit = 0; // write 1 to launch a job (self clearing)
  localparam int CtrlIrqEnBit = 1; // level interrupt enable for STATUS.DONE

  // STATUS bits
  localparam int StatusBusyBit = 0; // RO
  localparam int StatusDoneBit = 1; // W1C, sticky
  localparam int StatusErrBit  = 2; // W1C, sticky (TLAST mismatch on input stream)

  // Fixed fraction width of the INV_LEN register (UQ1.31).
  localparam int InvLenFrac = 31;

endpackage : rmsnorm_pkg
