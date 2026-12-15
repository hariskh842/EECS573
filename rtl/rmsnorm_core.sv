// -----------------------------------------------------------------------------
// rmsnorm_core.sv
//
// RMSNorm datapath + sequencer.  For each vector x[0..N-1]:
//
//     ms   = (sum_{i in S} xs_i^2) * (1/|S|) + eps      (S: elements used for statistics)
//     r    = 1/sqrt(ms)
//     y_i  = sat(round(x_i * r * gamma_i))
//
// Three engines work on a pool of NumBufs row buffers. A buffer cycles through
// FREE -> STATS -> READY -> FREE:
//
//   load engine   : FREE buffer   <- N/Lanes beats from s_axis; accumulate xs^2
//   stats engine  : STATS buffer  -> ms = acc * inv_len + eps -> rsqrt
//   output engine : READY buffer  -> 4-stage pipeline -> m_axis (Lanes per beat)
//
// Ablation knobs (design-space axes):
//   Lanes    (C) elements per cycle in and out (power of two)
//   NumBufs  (C) 1 = load and output of different rows never overlap
//                2 = double-buffered: row i+1 loads while row i is output
//   SqDrop   (B) xs = round(x / 2^SqDrop) before squaring (narrower squarers)
//   STAT_CFG (B) runtime: stride (subsampling) and partial length (pRMSNorm)
//   GammaEn  (D) 0 = gamma folded into the next layer: no gamma memory/multiplier
//   rsqrt    (A) RsqrtImpl, LutAddrWidth, NrIters, PwlAddrWidth
//
// Number formats (integers unless noted):
//   x      : signed DataWidth (scale-free; the host pre-scales eps)
//   gamma  : signed GammaWidth, GammaFrac fraction bits
//   y      : signed OutWidth, OutFrac fraction bits, saturating
//   inv_len: UQ1.31 = round(2^31 / |S|) (computed by the host)
//   eps    : unsigned 32b, MsFrac fraction bits, in units of x^2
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
  parameter int RsqrtImpl    = 0,
  parameter int LutAddrWidth = 6,
  parameter int NrIters      = 1,
  parameter int PwlAddrWidth = 5,
  parameter int Lanes        = 1,
  parameter int NumBufs      = 1,
  parameter int GammaEn      = 1,
  parameter int SqDrop       = 0,
  // Derived - do not override
  parameter int LenWidth      = $clog2(MaxLen + 1),
  parameter int ElemAddrWidth = $clog2(MaxLen),
  parameter int YWidth        = YFrac + 1
) (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  // Configuration (held stable by rmsnorm_csr while busy_o is high)
  input  logic                         start_i,
  input  logic [LenWidth-1:0]          vec_len_i,
  input  logic [31:0]                  inv_len_i,
  input  logic [31:0]                  eps_i,
  input  logic [31:0]                  num_rows_i,
  input  logic [4:0]                   stat_stride_i,  // log2 of subsampling stride
  input  logic [LenWidth-1:0]          stat_len_i,     // 0 = whole vector

  // Gamma write port (element index)
  input  logic                         gamma_we_i,
  input  logic [ElemAddrWidth-1:0]     gamma_waddr_i,
  input  logic [GammaWidth-1:0]        gamma_wdata_i,

  // Status
  output logic                         busy_o,
  output logic                         done_o,       // pulse: job finished
  output logic                         err_o,        // pulse: TLAST mismatch
  output logic [31:0]                  cycles_o,
  output logic [YWidth-1:0]            dbg_mant_o,
  output logic [7:0]                   dbg_shift_o,

  // Input stream (AXI4-Stream subset), Lanes elements per beat, element 0 in LSBs
  input  logic                         s_axis_tvalid_i,
  output logic                         s_axis_tready_o,
  input  logic [Lanes*DataWidth-1:0]   s_axis_tdata_i,
  input  logic                         s_axis_tlast_i,

  // Output stream (AXI4-Stream subset), Lanes elements per beat
  output logic                         m_axis_tvalid_o,
  input  logic                         m_axis_tready_i,
  output logic [Lanes*OutWidth-1:0]    m_axis_tdata_o,
  output logic                         m_axis_tlast_o
);

  // ---------------------------------------------------------------------------
  // Local parameters
  // ---------------------------------------------------------------------------
  localparam int InvLenFrac = rmsnorm_pkg::InvLenFrac;
  localparam int LaneBits   = $clog2(Lanes);                      // 0 for one lane
  localparam int MaxBeats   = MaxLen / Lanes;
  localparam int BeatAddrW  = $clog2(MaxBeats);
  localparam int BeatCntW   = $clog2(MaxBeats + 1);
  localparam int BufW       = (NumBufs > 1) ? $clog2(NumBufs) : 1;
  localparam int RowAddrW   = $clog2(NumBufs * MaxBeats);
  localparam int XsWidth    = (SqDrop > 0) ? (DataWidth - SqDrop + 1) : DataWidth;
  localparam int SqWidth    = 2 * XsWidth;
  localparam int SumWidth   = SqWidth + LaneBits;
  localparam int AccWidth   = SqWidth + $clog2(MaxLen);           // sum of squares
  localparam int MeanPWidth = AccWidth + 32;                      // acc * inv_len
  localparam int MeanShift  = InvLenFrac - MsFrac - 2 * SqDrop;
  localparam int MsWidth    = 2 * DataWidth + MsFrac + 1;         // mean square + eps
  localparam int ExpWidth   = 8;
  localparam int ShiftWidth = 8;
  localparam int ShiftBase  = YFrac + GammaFrac - OutFrac;        // output scaling
  localparam int P1Width    = DataWidth + YWidth + 1;             // x * mant
  localparam int P2Width    = P1Width + GammaWidth;               // x * mant * gamma
  localparam int RndWidth   = P2Width + 1;

  localparam logic signed [RndWidth-1:0] OutMaxExt = RndWidth'((2 ** (OutWidth - 1)) - 1);
  localparam logic signed [RndWidth-1:0] OutMinExt = RndWidth'(-(2 ** (OutWidth - 1)));

`ifndef SYNTHESIS
  initial begin
    if (Lanes < 1 || (Lanes & (Lanes - 1)) != 0) $fatal(1, "rmsnorm_core: Lanes must be a power of two");
    if (MaxLen % Lanes != 0 || MaxBeats < 2) $fatal(1, "rmsnorm_core: MaxLen must be >= 2*Lanes and a multiple of Lanes");
    if (NumBufs != 1 && NumBufs != 2) $fatal(1, "rmsnorm_core: NumBufs must be 1 or 2");
    if (MeanShift < 0) $fatal(1, "rmsnorm_core: MsFrac + 2*SqDrop must be <= 31");
    if (SqDrop < 0 || SqDrop >= DataWidth - 1) $fatal(1, "rmsnorm_core: bad SqDrop");
    if (MsWidth < 32) $fatal(1, "rmsnorm_core: MsWidth < 32 cannot hold eps");
    // Smallest exponent is -MsFrac/2; keep the output shift strictly positive.
    if (ShiftBase - MsFrac / 2 < 1) $fatal(1, "rmsnorm_core: YFrac+GammaFrac-OutFrac-MsFrac/2 must be >= 1");
  end
`endif

  function automatic logic [BufW-1:0] next_buf(input logic [BufW-1:0] b);
    next_buf = (NumBufs == 1) ? '0 : b + 1'b1;
  endfunction

  // ---------------------------------------------------------------------------
  // Global job control
  // ---------------------------------------------------------------------------
  logic        busy_q;
  logic [31:0] cycles_q;
  logic [31:0] rows_ld_q;      // rows fully loaded
  logic [31:0] rows_out_q;     // rows fully sent
  logic        job_start;
  logic        job_done;

  logic [BeatCntW-1:0] nbeats;           // beats per row
  logic [BeatCntW-1:0] nbeats_m1;
  assign nbeats    = BeatCntW'(vec_len_i >> LaneBits);
  assign nbeats_m1 = nbeats - BeatCntW'(1);
  assign job_start = start_i & ~busy_q;

  // Buffer state: free = !stats && !ready
  logic [NumBufs-1:0] bstats_q, bready_q;

  // ---------------------------------------------------------------------------
  // Load engine: s_axis -> row buffer, accumulate squares
  // ---------------------------------------------------------------------------
  logic [BufW-1:0]      ld_ptr_q;
  logic [BeatAddrW-1:0] in_beat_q;
  logic [AccWidth-1:0]  acc_run_q;
  logic                 ld_buf_free;
  logic                 in_fire, in_last, ld_row_done;

  assign ld_buf_free     = ~bstats_q[ld_ptr_q] & ~bready_q[ld_ptr_q];
  assign s_axis_tready_o = busy_q & (rows_ld_q != num_rows_i) & ld_buf_free;
  assign in_fire         = s_axis_tvalid_i & s_axis_tready_o;
  assign in_last         = (BeatCntW'(in_beat_q) == nbeats_m1);
  assign ld_row_done     = in_fire & in_last;

  // Per-lane squares, masked by the statistics configuration
  logic [LenWidth-1:0]       stride_mask;
  logic [Lanes*SqWidth-1:0]  sq_flat;
  logic [Lanes-1:0]          incl;
  logic [SumWidth-1:0]       sq_sum;

  assign stride_mask = ~({LenWidth{1'b1}} << stat_stride_i);

  for (genvar j = 0; j < Lanes; j++) begin : g_sq
    logic signed [DataWidth-1:0] x_lane;
    logic signed [XsWidth-1:0]   xs_lane;
    logic signed [SqWidth-1:0]   sq_lane;
    logic [LenWidth-1:0]         elem_idx;

    assign x_lane   = $signed(s_axis_tdata_i[j*DataWidth +: DataWidth]);
    assign elem_idx = (LenWidth'(in_beat_q) << LaneBits) + LenWidth'(j);
    assign incl[j]  = ((stat_len_i == '0) || (elem_idx < stat_len_i)) &&
                      ((elem_idx & stride_mask) == '0);

    if (SqDrop > 0) begin : g_drop
      // round-half-up, then drop SqDrop LSBs (one extra bit absorbs the carry)
      localparam int XRndW = DataWidth + 1;
      logic signed [XRndW-1:0] x_rnd;
      assign x_rnd   = {x_lane[DataWidth-1], x_lane} + XRndW'(1 << (SqDrop - 1));
      assign xs_lane = XsWidth'(x_rnd >>> SqDrop);
    end else begin : g_full
      assign xs_lane = x_lane;
    end

    assign sq_lane = xs_lane * xs_lane;   // always >= 0
    assign sq_flat[j*SqWidth +: SqWidth] = incl[j] ? $unsigned(sq_lane) : '0;
  end

  always_comb begin
    sq_sum = '0;
    for (int j = 0; j < Lanes; j++) begin
      sq_sum = sq_sum + SumWidth'(sq_flat[j*SqWidth +: SqWidth]);
    end
  end

  // ---------------------------------------------------------------------------
  // Stats engine: ms = acc * inv_len >> MeanShift + eps, then rsqrt
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {
    StIdle,
    StMean,
    StKick,
    StWait
  } st_state_e;

  st_state_e             st_state_q;
  logic [BufW-1:0]       st_ptr_q;
  logic [MsWidth-1:0]    ms_q;
  logic [AccWidth-1:0]   acc_sel;
  logic [MeanPWidth-1:0] mean_prod;
  logic [MsWidth-1:0]    ms_d;
  logic                  st_row_done;

  logic                       rsqrt_start;
  logic                       rsqrt_valid;
  logic                       rsqrt_busy;
  logic [YWidth-1:0]          rsqrt_mant;
  logic signed [ExpWidth-1:0] rsqrt_exp;
  logic signed [ExpWidth-1:0] shift_total;

  assign mean_prod   = {{32{1'b0}}, acc_sel} * {{AccWidth{1'b0}}, inv_len_i};
  assign ms_d        = MsWidth'(mean_prod >> MeanShift) + MsWidth'(eps_i);
  assign rsqrt_start = (st_state_q == StKick);
  assign st_row_done = (st_state_q == StWait) & rsqrt_valid;
  // Total right shift for the output stage: ShiftBase + k  (>= 1 by construction)
  assign shift_total = ExpWidth'(ShiftBase) + rsqrt_exp;

  rmsnorm_rsqrt #(
    .MsWidth      (MsWidth),
    .MsFrac       (MsFrac),
    .MantFrac     (MantFrac),
    .YFrac        (YFrac),
    .RsqrtImpl    (RsqrtImpl),
    .LutAddrWidth (LutAddrWidth),
    .NrIters      (NrIters),
    .PwlAddrWidth (PwlAddrWidth),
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

  // ---------------------------------------------------------------------------
  // Per-buffer metadata: accumulated sum, rsqrt mantissa, output shift
  // ---------------------------------------------------------------------------
  logic [NumBufs*AccWidth-1:0]   acc_buf;
  logic [NumBufs*YWidth-1:0]     mant_buf;
  logic [NumBufs*ShiftWidth-1:0] shift_buf;

  // Output engine signals used by the buffer state machine
  logic [BufW-1:0]      out_ptr_q;
  logic [BeatAddrW-1:0] rd_beat_q;
  logic                 rd_en, rd_last, out_row_issued;

  for (genvar b = 0; b < NumBufs; b++) begin : g_buf
    logic [AccWidth-1:0]   acc_q;
    logic [YWidth-1:0]     mant_q;
    logic [ShiftWidth-1:0] shift_q;
    logic                  stats_q, ready_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        acc_q   <= '0;
        mant_q  <= '0;
        shift_q <= '0;
        stats_q <= 1'b0;
        ready_q <= 1'b0;
      end else if (job_start) begin
        stats_q <= 1'b0;
        ready_q <= 1'b0;
      end else begin
        // The three engines always act on buffers in different states.
        if (ld_row_done && ld_ptr_q == BufW'(b)) begin
          acc_q   <= acc_run_q + AccWidth'(sq_sum);
          stats_q <= 1'b1;
        end
        if (st_row_done && st_ptr_q == BufW'(b)) begin
          mant_q  <= rsqrt_mant;
          shift_q <= ShiftWidth'($unsigned(shift_total));
          stats_q <= 1'b0;
          ready_q <= 1'b1;
        end
        if (out_row_issued && out_ptr_q == BufW'(b)) begin
          ready_q <= 1'b0;
        end
      end
    end

    assign bstats_q[b] = stats_q;
    assign bready_q[b] = ready_q;
    assign acc_buf[b*AccWidth +: AccWidth]       = acc_q;
    assign mant_buf[b*YWidth +: YWidth]          = mant_q;
    assign shift_buf[b*ShiftWidth +: ShiftWidth] = shift_q;
  end

  assign acc_sel = acc_buf[st_ptr_q * AccWidth +: AccWidth];

  // ---------------------------------------------------------------------------
  // Row buffer (NumBufs x MaxBeats words of Lanes*DataWidth) and gamma memory
  // ---------------------------------------------------------------------------
  logic [Lanes*DataWidth-1:0]  buf_rdata;
  logic [Lanes*GammaWidth-1:0] gamma_rdata;
  logic [RowAddrW-1:0]         row_waddr, row_raddr;

  if (NumBufs > 1) begin : g_addr_multi
    assign row_waddr = {ld_ptr_q, in_beat_q};
    assign row_raddr = {out_ptr_q, rd_beat_q};
  end else begin : g_addr_single
    assign row_waddr = in_beat_q;
    assign row_raddr = rd_beat_q;
  end

  rmsnorm_sram #(
    .Depth (NumBufs * MaxBeats),
    .Width (Lanes * DataWidth)
  ) u_row_buf (
    .clk_i   (clk_i),
    .we_i    (in_fire),
    .waddr_i (row_waddr),
    .wdata_i (s_axis_tdata_i),
    .re_i    (rd_en),
    .raddr_i (row_raddr),
    .rdata_o (buf_rdata)
  );

  if (GammaEn != 0) begin : g_gamma
    // One bank per lane so the host can write a single element at a time.
    for (genvar j = 0; j < Lanes; j++) begin : g_bank
      logic bank_we;
      if (Lanes > 1) begin : g_sel
        assign bank_we = gamma_we_i & (gamma_waddr_i[LaneBits-1:0] == LaneBits'(j));
      end else begin : g_one
        assign bank_we = gamma_we_i;
      end

      rmsnorm_sram #(
        .Depth (MaxBeats),
        .Width (GammaWidth)
      ) u_gamma_mem (
        .clk_i   (clk_i),
        .we_i    (bank_we),
        .waddr_i (BeatAddrW'(gamma_waddr_i >> LaneBits)),
        .wdata_i (gamma_wdata_i),
        .re_i    (rd_en),
        .raddr_i (rd_beat_q),
        .rdata_o (gamma_rdata[j*GammaWidth +: GammaWidth])
      );
    end
  end else begin : g_no_gamma
    // Gamma folded into the next layer: implicit gamma = 1.0 (2^GammaFrac).
    assign gamma_rdata = '0;
    logic unused_gamma;
    assign unused_gamma = ^{gamma_we_i, gamma_waddr_i, gamma_wdata_i, gamma_rdata};
  end

  // ---------------------------------------------------------------------------
  // Output engine: read READY buffers, 4-stage pipeline
  //   S0 issue SRAM read -> S1 p1 = x*mant -> S2 p2 = p1*gamma -> S3 round/sat -> out
  // All stages advance together on pipe_en (stall on output back-pressure).
  // mant/shift travel with the data so consecutive rows can share the pipeline.
  // ---------------------------------------------------------------------------
  logic                  pipe_en;
  logic                  s1_valid_q, s1_last_q;
  logic                  s2_valid_q, s2_last_q;
  logic                  s3_valid_q, s3_last_q;
  logic                  out_valid_q, out_last_q;
  logic [YWidth-1:0]     s1_mant_q;
  logic [ShiftWidth-1:0] s1_shift_q, s2_shift_q, s3_shift_q;
  logic [Lanes*OutWidth-1:0] out_data;

  assign pipe_en        = ~out_valid_q | m_axis_tready_i;
  assign rd_en          = pipe_en & busy_q & bready_q[out_ptr_q];
  assign rd_last        = (BeatCntW'(rd_beat_q) == nbeats_m1);
  assign out_row_issued = rd_en & rd_last;

  for (genvar j = 0; j < Lanes; j++) begin : g_lane
    logic signed [P1Width-1:0]    s1_prod;
    logic signed [P1Width-1:0]    p1_q;
    logic signed [P2Width-1:0]    s2_prod;
    logic signed [P2Width-1:0]    p2_q;
    logic signed [RndWidth-1:0]   rnd_half, rnd_sum, rnd_shr;
    logic [OutWidth-1:0]          sat_val;
    logic [OutWidth-1:0]          out_q;

    // S1: x * mant  (mant is unsigned -> zero-extend before signed multiply)
    assign s1_prod = P1Width'($signed(buf_rdata[j*DataWidth +: DataWidth])) *
                     P1Width'($signed({1'b0, s1_mant_q}));

    // S2: p1 * gamma, or p1 * 2^GammaFrac when gamma is folded away
    if (GammaEn != 0) begin : g_gmul
      logic signed [GammaWidth-1:0] gamma_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)      gamma_q <= '0;
        else if (pipe_en) gamma_q <= $signed(gamma_rdata[j*GammaWidth +: GammaWidth]);
      end
      assign s2_prod = P2Width'(p1_q) * P2Width'(gamma_q);
    end else begin : g_gshift
      assign s2_prod = P2Width'(p1_q) <<< GammaFrac;
    end

    // S3: round-half-up, arithmetic shift, saturate
    always_comb begin
      rnd_half = RndWidth'(1) <<< (s3_shift_q - ShiftWidth'(1));
      rnd_sum  = RndWidth'(p2_q) + rnd_half;
      rnd_shr  = rnd_sum >>> s3_shift_q;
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
        p1_q  <= '0;
        p2_q  <= '0;
        out_q <= '0;
      end else if (pipe_en) begin
        p1_q  <= s1_prod;
        p2_q  <= s2_prod;
        out_q <= sat_val;
      end
    end

    assign out_data[j*OutWidth +: OutWidth] = out_q;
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
      s1_mant_q   <= '0;
      s1_shift_q  <= '0;
      s2_shift_q  <= '0;
      s3_shift_q  <= '0;
    end else if (pipe_en) begin
      // S0 -> S1 (SRAM read data appears with s1_valid_q)
      s1_valid_q  <= rd_en;
      s1_last_q   <= out_row_issued;
      s1_mant_q   <= mant_buf[out_ptr_q * YWidth +: YWidth];
      s1_shift_q  <= shift_buf[out_ptr_q * ShiftWidth +: ShiftWidth];
      // S1 -> S2 -> S3 -> output register
      s2_valid_q  <= s1_valid_q;
      s2_last_q   <= s1_last_q;
      s2_shift_q  <= s1_shift_q;
      s3_valid_q  <= s2_valid_q;
      s3_last_q   <= s2_last_q;
      s3_shift_q  <= s2_shift_q;
      out_valid_q <= s3_valid_q;
      out_last_q  <= s3_last_q;
    end
  end

  // ---------------------------------------------------------------------------
  // Engine pointers, counters and job control
  // ---------------------------------------------------------------------------
  logic out_fire, row_out_done;
  assign out_fire     = out_valid_q & m_axis_tready_i;
  assign row_out_done = out_fire & out_last_q;
  assign job_done     = row_out_done & (rows_out_q == num_rows_i - 32'd1);

  logic [YWidth-1:0]     dbg_mant_q;
  logic [ShiftWidth-1:0] dbg_shift_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      busy_q      <= 1'b0;
      cycles_q    <= '0;
      rows_ld_q   <= '0;
      rows_out_q  <= '0;
      ld_ptr_q    <= '0;
      in_beat_q   <= '0;
      acc_run_q   <= '0;
      st_state_q  <= StIdle;
      st_ptr_q    <= '0;
      ms_q        <= '0;
      out_ptr_q   <= '0;
      rd_beat_q   <= '0;
      dbg_mant_q  <= '0;
      dbg_shift_q <= '0;
    end else if (job_start) begin
      busy_q     <= 1'b1;
      cycles_q   <= 32'd1;
      rows_ld_q  <= '0;
      rows_out_q <= '0;
      ld_ptr_q   <= '0;
      in_beat_q  <= '0;
      acc_run_q  <= '0;
      st_state_q <= StIdle;
      st_ptr_q   <= '0;
      out_ptr_q  <= '0;
      rd_beat_q  <= '0;
    end else begin
      if (busy_q) cycles_q <= cycles_q + 32'd1;
      if (job_done) busy_q <= 1'b0;

      // Load engine
      if (in_fire) begin
        if (in_last) begin
          in_beat_q <= '0;
          acc_run_q <= '0;
          ld_ptr_q  <= next_buf(ld_ptr_q);
          rows_ld_q <= rows_ld_q + 32'd1;
        end else begin
          in_beat_q <= in_beat_q + 1'b1;
          acc_run_q <= acc_run_q + AccWidth'(sq_sum);
        end
      end

      // Stats engine
      case (st_state_q)
        StIdle: if (bstats_q[st_ptr_q]) st_state_q <= StMean;
        StMean: begin
          ms_q       <= ms_d;
          st_state_q <= StKick;
        end
        StKick: st_state_q <= StWait;
        StWait: begin
          if (rsqrt_valid) begin
            dbg_mant_q  <= rsqrt_mant;
            dbg_shift_q <= ShiftWidth'($unsigned(shift_total));
            st_ptr_q    <= next_buf(st_ptr_q);
            st_state_q  <= StIdle;
          end
        end
        default: st_state_q <= StIdle;
      endcase

      // Output engine
      if (rd_en) begin
        if (rd_last) begin
          rd_beat_q <= '0;
          out_ptr_q <= next_buf(out_ptr_q);
        end else begin
          rd_beat_q <= rd_beat_q + 1'b1;
        end
      end
      if (row_out_done) rows_out_q <= rows_out_q + 32'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  assign busy_o          = busy_q;
  assign done_o          = job_done;
  assign err_o           = in_fire & (s_axis_tlast_i != in_last);
  assign cycles_o        = cycles_q;
  assign dbg_mant_o      = dbg_mant_q;
  assign dbg_shift_o     = dbg_shift_q;

  assign m_axis_tvalid_o = out_valid_q;
  assign m_axis_tdata_o  = out_data;
  assign m_axis_tlast_o  = out_last_q;

`ifndef SYNTHESIS
  // Simple immediate assertions (Verilator: --assert). Uses the same async
  // reset form as the design flops so rst_ni is never used synchronously.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // nothing to check in reset
    end else begin
      if (rsqrt_start && rsqrt_busy) $error("rmsnorm_core: rsqrt started while busy");
      if (st_row_done && shift_total < 1)
        $error("rmsnorm_core: non-positive output shift %0d", shift_total);
      if (ld_row_done && bstats_q[ld_ptr_q])
        $error("rmsnorm_core: loading into a buffer that is not free");
    end
  end
`endif

endmodule : rmsnorm_core
