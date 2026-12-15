// -----------------------------------------------------------------------------
// rmsnorm_csr.sv
//
// APB3 (zero wait-state) register file for the RMSNorm accelerator.
// See rmsnorm_pkg.sv for the register map.
//
// Error responses (PSLVERR=1, write has no effect):
//   * access to an unmapped / misaligned address
//   * write to a read-only register
//   * write to a configuration register or gamma memory while BUSY
//   * START while BUSY, or START with VEC_LEN outside [1, MaxLen], VEC_LEN not a
//     multiple of Lanes, or NUM_ROWS == 0
//   * GAMMA_DATA write with GAMMA_IDX >= MaxLen, or when GammaEn == 0
// -----------------------------------------------------------------------------

module rmsnorm_csr #(
  parameter int          MaxLen     = 1024,
  parameter int          GammaWidth = 16,
  parameter int          Lanes      = 1,
  parameter int          GammaEn    = 1,
  parameter logic [31:0] HwParams0  = 32'h0,
  parameter logic [31:0] HwParams1  = 32'h0,
  parameter logic [31:0] HwParams2  = 32'h0,
  parameter logic [31:0] HwParams3  = 32'h0,
  parameter logic [31:0] HwParams4  = 32'h0,
  // Derived - do not override
  parameter int          LenWidth   = $clog2(MaxLen + 1),
  parameter int          AddrWidth  = $clog2(MaxLen),
  parameter int          PAddrWidth = rmsnorm_pkg::ApbAddrWidth
) (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  // APB3 slave
  input  logic                  psel_i,
  input  logic                  penable_i,
  input  logic                  pwrite_i,
  input  logic [PAddrWidth-1:0] paddr_i,
  input  logic [31:0]           pwdata_i,
  output logic [31:0]           prdata_o,
  output logic                  pready_o,
  output logic                  pslverr_o,

  // Interrupt (level, = IRQ_EN & STATUS.DONE)
  output logic                  irq_o,

  // Configuration to core
  output logic                  start_o,
  output logic [LenWidth-1:0]   vec_len_o,
  output logic [31:0]           inv_len_o,
  output logic [31:0]           eps_o,
  output logic [31:0]           num_rows_o,
  output logic [4:0]            stat_stride_o,
  output logic [LenWidth-1:0]   stat_len_o,

  // Gamma write port to core
  output logic                  gamma_we_o,
  output logic [AddrWidth-1:0]  gamma_waddr_o,
  output logic [GammaWidth-1:0] gamma_wdata_o,

  // Status from core
  input  logic                  busy_i,
  input  logic                  done_i,
  input  logic                  err_i,
  input  logic [31:0]           cycles_i,
  input  logic [31:0]           dbg_rsqrt_i
);

  // ---------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------
  logic                irq_en_q;
  logic                done_q;
  logic                err_q;
  logic                start_q;
  logic [LenWidth-1:0] vec_len_q;
  logic [31:0]         inv_len_q;
  logic [31:0]         eps_q;
  logic [31:0]         num_rows_q;
  logic [4:0]          stat_stride_q;
  logic [LenWidth-1:0] stat_len_q;
  logic [LenWidth-1:0] gamma_idx_q;
  logic                gamma_we_q;
  logic [AddrWidth-1:0]  gamma_waddr_q;
  logic [GammaWidth-1:0] gamma_wdata_q;

  // ---------------------------------------------------------------------------
  // APB decode
  // ---------------------------------------------------------------------------
  logic apb_access, apb_write;
  logic cfg_valid;
  logic slverr;
  logic [31:0] rdata;

  assign apb_access = psel_i & penable_i;
  assign apb_write  = apb_access & pwrite_i;

  assign cfg_valid  = (vec_len_q != '0) &&
                      (vec_len_q <= LenWidth'(MaxLen)) &&
                      ((vec_len_q & LenWidth'(Lanes - 1)) == '0) &&
                      (num_rows_q != 32'd0);

  always_comb begin
    slverr = 1'b0;
    rdata  = 32'd0;
    case (paddr_i)
      rmsnorm_pkg::RegCtrl: begin
        rdata[rmsnorm_pkg::CtrlIrqEnBit] = irq_en_q;
        if (pwrite_i && pwdata_i[rmsnorm_pkg::CtrlStartBit] && (busy_i || !cfg_valid)) slverr = 1'b1;
      end
      rmsnorm_pkg::RegStatus: begin
        rdata[rmsnorm_pkg::StatusBusyBit] = busy_i;
        rdata[rmsnorm_pkg::StatusDoneBit] = done_q;
        rdata[rmsnorm_pkg::StatusErrBit]  = err_q;
      end
      rmsnorm_pkg::RegVecLen: begin
        rdata = 32'(vec_len_q);
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegInvLen: begin
        rdata = inv_len_q;
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegEps: begin
        rdata = eps_q;
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegNumRows: begin
        rdata = num_rows_q;
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegGammaIdx: begin
        rdata = 32'(gamma_idx_q);
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegGammaData: begin
        // write-only; reads return 0
        if (pwrite_i && (busy_i || (GammaEn == 0) || (gamma_idx_q >= LenWidth'(MaxLen)))) slverr = 1'b1;
      end
      rmsnorm_pkg::RegCycles: begin
        rdata = cycles_i;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegDbgRsqrt: begin
        rdata = dbg_rsqrt_i;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegHwParams0: begin
        rdata = HwParams0;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegHwParams1: begin
        rdata = HwParams1;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegHwParams2: begin
        rdata = HwParams2;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegId: begin
        rdata = rmsnorm_pkg::RmsnormId;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegStatCfg: begin
        rdata = 32'(stat_stride_q);
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegStatLen: begin
        rdata = 32'(stat_len_q);
        if (pwrite_i && busy_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegHwParams3: begin
        rdata = HwParams3;
        if (pwrite_i) slverr = 1'b1;
      end
      rmsnorm_pkg::RegHwParams4: begin
        rdata = HwParams4;
        if (pwrite_i) slverr = 1'b1;
      end
      default: slverr = 1'b1;
    endcase
  end

  logic wr_ok;
  assign wr_ok = apb_write & ~slverr;

  // ---------------------------------------------------------------------------
  // Register updates
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      irq_en_q      <= 1'b0;
      done_q        <= 1'b0;
      err_q         <= 1'b0;
      start_q       <= 1'b0;
      vec_len_q     <= '0;
      inv_len_q     <= '0;
      eps_q         <= '0;
      num_rows_q    <= 32'd1;
      stat_stride_q <= '0;
      stat_len_q    <= '0;
      gamma_idx_q   <= '0;
      gamma_we_q    <= 1'b0;
      gamma_waddr_q <= '0;
      gamma_wdata_q <= '0;
    end else begin
      start_q    <= 1'b0;
      gamma_we_q <= 1'b0;

      if (wr_ok) begin
        case (paddr_i)
          rmsnorm_pkg::RegCtrl: begin
            irq_en_q <= pwdata_i[rmsnorm_pkg::CtrlIrqEnBit];
            if (pwdata_i[rmsnorm_pkg::CtrlStartBit]) begin
              start_q <= 1'b1;
            end
          end
          rmsnorm_pkg::RegVecLen:   vec_len_q   <= pwdata_i[LenWidth-1:0];
          rmsnorm_pkg::RegInvLen:   inv_len_q   <= pwdata_i;
          rmsnorm_pkg::RegEps:      eps_q       <= pwdata_i;
          rmsnorm_pkg::RegNumRows:  num_rows_q  <= pwdata_i;
          rmsnorm_pkg::RegStatCfg:  stat_stride_q <= pwdata_i[4:0];
          rmsnorm_pkg::RegStatLen:  stat_len_q    <= pwdata_i[LenWidth-1:0];
          rmsnorm_pkg::RegGammaIdx: gamma_idx_q <= pwdata_i[LenWidth-1:0];
          rmsnorm_pkg::RegGammaData: begin
            gamma_we_q    <= 1'b1;
            gamma_waddr_q <= gamma_idx_q[AddrWidth-1:0];
            gamma_wdata_q <= pwdata_i[GammaWidth-1:0];
            gamma_idx_q   <= gamma_idx_q + LenWidth'(1);
          end
          default: ;
        endcase
      end

      // STATUS: START clears, W1C clears, hardware events set (set wins).
      if (wr_ok && (paddr_i == rmsnorm_pkg::RegCtrl) && pwdata_i[rmsnorm_pkg::CtrlStartBit]) begin
        done_q <= 1'b0;
        err_q  <= 1'b0;
      end else if (wr_ok && (paddr_i == rmsnorm_pkg::RegStatus)) begin
        if (pwdata_i[rmsnorm_pkg::StatusDoneBit]) done_q <= 1'b0;
        if (pwdata_i[rmsnorm_pkg::StatusErrBit])  err_q  <= 1'b0;
      end
      if (done_i) done_q <= 1'b1;
      if (err_i)  err_q  <= 1'b1;
    end
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  assign prdata_o      = rdata;
  assign pready_o      = 1'b1;
  assign pslverr_o     = apb_access & slverr;
  assign irq_o         = irq_en_q & done_q;

  assign start_o       = start_q;
  assign vec_len_o     = vec_len_q;
  assign inv_len_o     = inv_len_q;
  assign eps_o         = eps_q;
  assign num_rows_o    = num_rows_q;
  assign stat_stride_o = stat_stride_q;
  assign stat_len_o    = stat_len_q;

  assign gamma_we_o    = gamma_we_q;
  assign gamma_waddr_o = gamma_waddr_q;
  assign gamma_wdata_o = gamma_wdata_q;

endmodule : rmsnorm_csr
