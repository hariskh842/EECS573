// -----------------------------------------------------------------------------
// rmsnorm_core.sv
//
// RMSNorm datapath + sequencer.  For each vector x[0..N-1]:
//
//     ms   = (sum_i x_i^2) * (1/N) + eps
//     r    = 1/sqrt(ms)
//     y_i  = sat(round(x_i * r * gamma_i))
//
// Dataflow per row (one lane, no overlap between rows yet):
//
//   StLoad  : accept N elements on s_axis, store in row buffer, accumulate x^2
//   StMean  : ms = acc * inv_len + eps                    (1 cycle)
//   StKick  : launch rsqrt                                (1 cycle)
//   StWait  : wait for rsqrt result                       (4 + 3*NrIters cycles)
//   StNorm  : stream N elements out through a 4-stage pipeline
//
// Number formats (integers unless noted):
//   x      : signed DataWidth (real scale is irrelevant: RMSNorm is scale
//            invariant except for eps, which the host pre-scales)
//   gamma  : signed GammaWidth, GammaFrac fraction bits
//   y      : signed OutWidth, OutFrac fraction bits, saturating
//   inv_len: UQ1.31
//   eps    : unsigned 32b, MsFrac fraction bits, in units of x^2
//
// Output pipeline (all stages advance together on pipe_en, which stalls on
// output back-pressure):
//   S0 issue SRAM read -> S1 p1 = x*mant -> S2 p2 = p1*gamma -> S3 round/sat -> out
// -----------------------------------------------------------------------------

module rmsnorm_core #(
  parameter int DataWidth    = 16,
  parameter int GammaWidth   = 16,
  parameter int GammaFrac    = 12,
  parameter int OutWidth     = 16,
  parameter int OutFrac      = 10,
  parameter int MaxLen       = 1024,
  parameter int MsFrac       = 16,
  parameter int MantFrac     = 14,
  parameter int YFrac        = 15,
  parameter int LutAddrWidth = 6,
  parameter int NrIters      = 1,
  // Derived - do not override
  parameter int LenWidth     = $clog2(MaxLen + 1),
  parameter int AddrWidth    = $clog2(MaxLen),
  parameter int YWidth       = YFrac + 1
) (
  input  logic                  clk_i,
  input  logic                  rst_ni,

  // Configuration (held stable by rmsnorm_csr while busy_o is high)
  input  logic                  start_i,
  input  logic [LenWidth-1:0]   vec_len_i,
  input  logic [31:0]           inv_len_i,
  input  logic [31:0]           eps_i,
  input  logic [31:0]           num_rows_i,

  // Gamma write port
  input  logic                  gamma_we_i,
  input  logic [AddrWidth-1:0]  gamma_waddr_i,
  input  logic [GammaWidth-1:0] gamma_wdata_i,

  // Status
  output logic                  busy_o,
  output logic                  done_o,       // pulse: job finished
  output logic                  err_o,        // pulse: TLAST mismatch
  output logic [31:0]           cycles_o,
  output logic [YWidth-1:0]     dbg_mant_o,
  output logic [7:0]            dbg_shift_o,

  // Input stream (AXI4-Stream subset)
  input  logic                  s_axis_tvalid_i,
  output logic                  s_axis_tready_o,
  input  logic [DataWidth-1:0]  s_axis_tdata_i,
  input  logic                  s_axis_tlast_i,

  // Output stream (AXI4-Stream subset)
  output logic                  m_axis_tvalid_o,
  input  logic                  m_axis_tready_i,
  output logic [OutWidth-1:0]   m_axis_tdata_o,
  output logic                  m_axis_tlast_o
);

  // ---------------------------------------------------------------------------
  // Local parameters
  // ---------------------------------------------------------------------------
  localparam int InvLenFrac = rmsnorm_pkg::InvLenFrac;
  localparam int AccWidth   = 2 * DataWidth + $clog2(MaxLen);   // sum of squares
  localparam int MeanPWidth = AccWidth + 32;                    // acc * inv_len
  localparam int MsWidth    = 2 * DataWidth + MsFrac + 1;       // mean square + eps
  localparam int ExpWidth   = 8;
  localparam int ShiftWidth = 8;
  localparam int ShiftBase  = YFrac + GammaFrac - OutFrac;      // output scaling
  localparam int SqWidth    = 2 * DataWidth;
  localparam int P1Width    = DataWidth + YWidth + 1;           // x * mant
  localparam int P2Width    = P1Width + GammaWidth;             // x * mant * gamma
  localparam int RndWidth   = P2Width + 1;

  localparam logic signed [RndWidth-1:0] OutMaxExt = RndWidth'((2 ** (OutWidth - 1)) - 1);
  localparam logic signed [RndWidth-1:0] OutMinExt = RndWidth'(-(2 ** (OutWidth - 1)));

`ifndef SYNTHESIS
  initial begin
    if (MaxLen < 2) $fatal(1, "rmsnorm_core: MaxLen must be >= 2");
    if (MsFrac > InvLenFrac) $fatal(1, "rmsnorm_core: MsFrac must be <= 31");
    if (MsWidth < 32) $fatal(1, "rmsnorm_core: MsWidth < 32 cannot hold eps");
    // Smallest exponent is -MsFrac/2; keep the output shift strictly positive.
    if (ShiftBase - MsFrac / 2 < 1) $fatal(1, "rmsnorm_core: YFrac+GammaFrac-OutFrac-MsFrac/2 must be >= 1");
  end
`endif

  // ---------------------------------------------------------------------------
  // Sequencer
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    StIdle,
    StLoad,
    StMean,
    StKick,
    StWait,
    StNorm
  } state_e;

  state_e state_q, state_d;

  logic [LenWidth-1:0]   in_cnt_q;
  logic [LenWidth-1:0]   rd_cnt_q;
  logic [31:0]           rows_left_q;
  logic [AccWidth-1:0]   acc_q;
  logic [MsWidth-1:0]    ms_q;
  logic [YWidth-1:0]     mant_q;
  logic [ShiftWidth-1:0] shift_q;
  logic [31:0]           cycles_q;

  // Handshakes
  logic in_fire, out_fire;
  logic in_last_elem;   // current input is element N-1
  logic row_done;       // last element of the row left the output register
  logic last_row;

  // rsqrt
  logic                       rsqrt_start;
  logic                       rsqrt_valid;
  logic                       rsqrt_busy;
  logic [YWidth-1:0]          rsqrt_mant;
  logic signed [ExpWidth-1:0] rsqrt_exp;

  // Output pipeline
  logic                pipe_en;
  logic                rd_en;
  logic                s1_valid_q, s1_last_q;
  logic                s2_valid_q, s2_last_q;
  logic                s3_valid_q, s3_last_q;
  logic                out_valid_q, out_last_q;
  logic [OutWidth-1:0] out_data_q;

  assign s_axis_tready_o = (state_q == StLoad);
  assign in_fire         = s_axis_tvalid_i & s_axis_tready_o;
  assign in_last_elem    = (in_cnt_q == (vec_len_i - LenWidth'(1)));

  assign out_fire        = out_valid_q & m_axis_tready_i;
  assign row_done        = out_fire & out_last_q;
  assign last_row        = (rows_left_q == 32'd1);

  assign rsqrt_start     = (state_q == StKick);

  always_comb begin
    state_d = state_q;
    case (state_q)
      StIdle: if (start_i)                    state_d = StLoad;
      StLoad: if (in_fire && in_last_elem)    state_d = StMean;
      StMean:                                 state_d = StKick;
      StKick:                                 state_d = StWait;
      StWait: if (rsqrt_valid)                state_d = StNorm;
      StNorm: if (row_done)                   state_d = last_row ? StIdle : StLoad;
      default:                                state_d = StIdle;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Load phase: buffer + sum of squares
  // ---------------------------------------------------------------------------
  logic signed [DataWidth-1:0] x_in;
  logic signed [SqWidth-1:0]   x_sq;
  logic [AccWidth-1:0]         acc_add;

  assign x_in    = $signed(s_axis_tdata_i);
  assign x_sq    = x_in * x_in;   // always >= 0
  assign acc_add = {{(AccWidth - SqWidth){1'b0}}, $unsigned(x_sq)};

  // ---------------------------------------------------------------------------
  // Mean phase: ms = acc * inv_len >> (31 - MsFrac) + eps
  // ---------------------------------------------------------------------------
  logic [MeanPWidth-1:0] mean_prod;
  logic [MsWidth-1:0]    ms_d;

  assign mean_prod = {{32{1'b0}}, acc_q} * {{AccWidth{1'b0}}, inv_len_i};
  assign ms_d      = MsWidth'(mean_prod >> (InvLenFrac - MsFrac)) + MsWidth'(eps_i);

  // ---------------------------------------------------------------------------
  // Reciprocal square root
  // ---------------------------------------------------------------------------
`ifdef RMSNORM_RSQRT_QUAKE
  rmsnorm_rsqrt_quake #(
`else
  rmsnorm_rsqrt #(
`endif
    .MsWidth      (MsWidth),
    .MsFrac       (MsFrac),
    .MantFrac     (MantFrac),
    .YFrac        (YFrac),
    .LutAddrWidth (LutAddrWidth),
    .NrIters      (NrIters),
    .ExpWidth     (ExpWidth)
  ) u_rsqrt (
    .clk_i     (clk_i),
    .rst_ni    (rst_ni),
    .start_i   (rsqrt_start),
    .operand_i (ms_q),
    .busy_o    (rsqrt_busy),
    .valid_o   (rsqrt_valid),
    .mant_o    (rsqrt_mant),
    .exp_o     (rsqrt_exp)
  );

  // Total right shift for the output stage: ShiftBase + k  (>= 1 by construction)
  logic signed [ExpWidth-1:0] shift_total;
  assign shift_total = ExpWidth'(ShiftBase) + rsqrt_exp;

  // ---------------------------------------------------------------------------
  // Row buffer and gamma memory
  // ---------------------------------------------------------------------------
  logic [DataWidth-1:0]  buf_rdata;
  logic [GammaWidth-1:0] gamma_rdata;

  rmsnorm_sram #(
    .Depth (MaxLen),
    .Width (DataWidth)
  ) u_row_buf (
    .clk_i   (clk_i),
    .we_i    (in_fire),
    .waddr_i (in_cnt_q[AddrWidth-1:0]),
    .wdata_i (s_axis_tdata_i),
    .re_i    (rd_en),
    .raddr_i (rd_cnt_q[AddrWidth-1:0]),
    .rdata_o (buf_rdata)
  );

  rmsnorm_sram #(
    .Depth (MaxLen),
    .Width (GammaWidth)
  ) u_gamma_mem (
    .clk_i   (clk_i),
    .we_i    (gamma_we_i),
    .waddr_i (gamma_waddr_i),
    .wdata_i (gamma_wdata_i),
    .re_i    (rd_en),
    .raddr_i (rd_cnt_q[AddrWidth-1:0]),
    .rdata_o (gamma_rdata)
  );

  // ---------------------------------------------------------------------------
  // Output pipeline
  // ---------------------------------------------------------------------------
  assign pipe_en = ~out_valid_q | m_axis_tready_i;
  assign rd_en   = pipe_en & (state_q == StNorm) & (rd_cnt_q < vec_len_i);

  // S1: x * mant  (mant is unsigned -> zero-extend before signed multiply)
  logic signed [P1Width-1:0]    s1_prod;
  logic signed [P1Width-1:0]    p1_q;
  logic signed [GammaWidth-1:0] gamma_q;

  assign s1_prod = P1Width'($signed(buf_rdata)) * P1Width'($signed({1'b0, mant_q}));

  // S2: p1 * gamma
  logic signed [P2Width-1:0] s2_prod;
  logic signed [P2Width-1:0] p2_q;

  assign s2_prod = P2Width'(p1_q) * P2Width'(gamma_q);

  // S3: round-half-up, arithmetic shift, saturate
  logic signed [RndWidth-1:0] rnd_half;
  logic signed [RndWidth-1:0] rnd_sum;
  logic signed [RndWidth-1:0] rnd_shr;
  logic [OutWidth-1:0]        sat_val;

  always_comb begin
    rnd_half = RndWidth'(1) <<< (shift_q - ShiftWidth'(1));
    rnd_sum  = RndWidth'(p2_q) + rnd_half;
    rnd_shr  = rnd_sum >>> shift_q;
    if (rnd_shr > OutMaxExt) begin
      sat_val = OutMaxExt[OutWidth-1:0];
    end else if (rnd_shr < OutMinExt) begin
      sat_val = OutMinExt[OutWidth-1:0];
    end else begin
      sat_val = rnd_shr[OutWidth-1:0];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s1_valid_q  <= 1'b0;
      s1_last_q   <= 1'b0;
      s2_valid_q  <= 1'b0;
      s2_last_q   <= 1'b0;
      s3_valid_q  <= 1'b0;
      s3_last_q   <= 1'b0;
      out_valid_q <= 1'b0;
      out_last_q  <= 1'b0;
      p1_q        <= '0;
      gamma_q     <= '0;
      p2_q        <= '0;
      out_data_q  <= '0;
    end else if (pipe_en) begin
      // S0 -> S1 (SRAM read data appears with s1_valid_q)
      s1_valid_q  <= rd_en;
      s1_last_q   <= rd_en & (rd_cnt_q == (vec_len_i - LenWidth'(1)));
      // S1 -> S2
      s2_valid_q  <= s1_valid_q;
      s2_last_q   <= s1_last_q;
      p1_q        <= s1_prod;
      gamma_q     <= $signed(gamma_rdata);
      // S2 -> S3
      s3_valid_q  <= s2_valid_q;
      s3_last_q   <= s2_last_q;
      p2_q        <= s2_prod;
      // S3 -> output register
      out_valid_q <= s3_valid_q;
      out_last_q  <= s3_last_q;
      out_data_q  <= sat_val;
    end
  end

  // ---------------------------------------------------------------------------
  // Control registers
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q     <= StIdle;
      in_cnt_q    <= '0;
      rd_cnt_q    <= '0;
      rows_left_q <= '0;
      acc_q       <= '0;
      ms_q        <= '0;
      mant_q      <= '0;
      shift_q     <= '0;
      cycles_q    <= '0;
    end else begin
      state_q <= state_d;

      // Performance counter: cycles from START until DONE
      if (state_q == StIdle && start_i) begin
        cycles_q <= 32'd1;
      end else if (state_q != StIdle) begin
        cycles_q <= cycles_q + 32'd1;
      end

      case (state_q)
        StIdle: begin
          if (start_i) begin
            rows_left_q <= num_rows_i;
            in_cnt_q    <= '0;
            acc_q       <= '0;
          end
        end
        StLoad: begin
          if (in_fire) begin
            in_cnt_q <= in_cnt_q + LenWidth'(1);
            acc_q    <= acc_q + acc_add;
          end
        end
        StMean: begin
          ms_q <= ms_d;
        end
        StWait: begin
          if (rsqrt_valid) begin
            mant_q   <= rsqrt_mant;
            shift_q  <= ShiftWidth'($unsigned(shift_total));
            rd_cnt_q <= '0;
          end
        end
        StNorm: begin
          if (rd_en) begin
            rd_cnt_q <= rd_cnt_q + LenWidth'(1);
          end
          if (row_done) begin
            rows_left_q <= rows_left_q - 32'd1;
            in_cnt_q    <= '0;
            acc_q       <= '0;
          end
        end
        default: ;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  assign busy_o          = (state_q != StIdle);
  assign done_o          = (state_q == StNorm) & row_done & last_row;
  assign err_o           = in_fire & (s_axis_tlast_i != in_last_elem);
  assign cycles_o        = cycles_q;
  assign dbg_mant_o      = mant_q;
  assign dbg_shift_o     = shift_q;

  assign m_axis_tvalid_o = out_valid_q;
  assign m_axis_tdata_o  = out_data_q;
  assign m_axis_tlast_o  = out_last_q;

`ifndef SYNTHESIS
  // Simple immediate assertions (Verilator: --assert). Uses the same async
  // reset form as the design flops so rst_ni is never used synchronously.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // nothing to check in reset
    end else begin
      if (rsqrt_start && rsqrt_busy) $error("rmsnorm_core: rsqrt started while busy");
      if (state_q == StWait && rsqrt_valid && shift_total < 1)
        $error("rmsnorm_core: non-positive output shift %0d", shift_total);
    end
  end
`endif

endmodule : rmsnorm_core
