// -----------------------------------------------------------------------------
// rmsnorm_rsqrt.sv
//
// Fixed-point reciprocal square root:  r = 1 / sqrt(v)
//
//   operand_i : unsigned, value v = operand_i * 2^-MsFrac        (MsFrac even)
//   result    : r = mant_o * 2^-YFrac * 2^-exp_o
//               mant_o is UQ1.YFrac in (0.5, 1.0]
//               exp_o  is a signed power-of-two exponent
//
// Common front end (block floating point):
//   v = m * 2^(2k), m in [1, 4)   via a leading-one detector on bit pairs
//
// 1/sqrt(m) engine, selected by RsqrtImpl (ablation axis A):
//   0  LUT seed + Newton-Raphson        rmsnorm_rsqrt_nr     (SeedImpl 0)
//   1  fast-inverse-sqrt seed + NR      rmsnorm_rsqrt_nr     (SeedImpl 1)
//   2  piecewise-linear                 rmsnorm_rsqrt_pwl_eng
//   3  bit-serial sqrt + division       rmsnorm_rsqrt_serial
//
// Latency = 3 + engine latency cycles from start_i to valid_o.
// -----------------------------------------------------------------------------

module rmsnorm_rsqrt #(
  parameter int MsWidth      = 49, // operand width
  parameter int MsFrac       = 16, // operand fraction bits (must be even)
  parameter int MantFrac     = 14, // fraction bits of the normalised mantissa
  parameter int YFrac        = 15, // fraction bits of the result mantissa
  parameter int RsqrtImpl    = 0,
  parameter int LutAddrWidth = 6,  // LUT seed index bits        (RsqrtImpl 0)
  parameter int NrIters      = 1,  // Newton-Raphson iterations  (RsqrtImpl 0, 1)
  parameter int PwlAddrWidth = 5,  // PWL segment index bits     (RsqrtImpl 2)
  parameter int PwlC1Frac    = 16, // PWL slope fraction bits    (RsqrtImpl 2)
  parameter int ExpWidth     = 8,  // signed exponent width
  // Derived - do not override
  parameter int YWidth       = YFrac + 1
) (
  input  logic                       clk_i,
  input  logic                       rst_ni,

  input  logic                       start_i,   // pulse: capture operand_i
  input  logic [MsWidth-1:0]         operand_i,
  output logic                       busy_o,
  output logic                       valid_o,   // pulse: result ready
  output logic [YWidth-1:0]          mant_o,
  output logic signed [ExpWidth-1:0] exp_o
);

  // ---------------------------------------------------------------------------
  // Local parameters
  // ---------------------------------------------------------------------------
  localparam int MantWidth = MantFrac + 2;                     // UQ2.MantFrac
  localparam int NormWidth = MsWidth + 1;                      // one guard bit on top
  localparam int IdxWidth  = $clog2(MsWidth);                  // leading-one index
  localparam int PairWidth = MsWidth + (MsWidth % 2);          // even width for pair scan

`ifndef SYNTHESIS
  initial begin
    if ((MsFrac % 2) != 0) $fatal(1, "rmsnorm_rsqrt: MsFrac must be even");
    if (NormWidth < MantWidth) $fatal(1, "rmsnorm_rsqrt: MsWidth too small for MantFrac");
    if (RsqrtImpl < 0 || RsqrtImpl > 3) $fatal(1, "rmsnorm_rsqrt: RsqrtImpl must be 0..3");
    // Engine-specific parameters (each is only used by one engine variant)
    if (LutAddrWidth < 2 || NrIters < 0 || PwlAddrWidth < 2 || PwlC1Frac < 1)
      $fatal(1, "rmsnorm_rsqrt: bad engine parameters");
  end
`endif

  // ---------------------------------------------------------------------------
  // FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    RsIdle,
    RsNorm,
    RsStart,
    RsWait,
    RsDone
  } rs_state_e;

  rs_state_e state_q, state_d;

  logic [MsWidth-1:0]         operand_q;
  logic                       zero_q;
  logic [MantWidth-1:0]       mant_in_q;  // normalised m, UQ2.MantFrac
  logic signed [ExpWidth-1:0] exp_q;
  logic [YWidth-1:0]          y_q;

  logic                       eng_start;
  logic                       eng_valid;
  logic [YWidth-1:0]          eng_y;

  // ---------------------------------------------------------------------------
  // Normalisation (combinational, from operand_q)
  // ---------------------------------------------------------------------------
  // Leading-one detection on bit *pairs*: returns the (even) index of the most
  // significant non-zero pair, i.e. the leading-one index rounded down to even.
  function automatic logic [IdxWidth-1:0] msb_pair_index(input logic [PairWidth-1:0] val);
    msb_pair_index = '0;
    for (int i = 0; i < PairWidth; i = i + 2) begin
      if (val[i] | val[i+1]) msb_pair_index = IdxWidth'(i);
    end
  endfunction

  logic [IdxWidth-1:0]        even_idx;   // leading-one index rounded down to even
  logic [IdxWidth-1:0]        norm_shamt;
  logic [MantWidth-1:0]       mant_norm;
  logic signed [ExpWidth-1:0] exp_norm;

  always_comb begin
    even_idx   = msb_pair_index(PairWidth'(operand_q));
    // Place bit 'even_idx' at position NormWidth-2 so the top two bits hold
    // the integer part of m in [1, 4); keep only the top MantWidth bits.
    norm_shamt = IdxWidth'(MsWidth - 1) - even_idx;
    mant_norm  = MantWidth'(({1'b0, operand_q} << norm_shamt) >> (NormWidth - MantWidth));
    // k = (even_idx - MsFrac) / 2  (exact: both even)
    exp_norm   = (ExpWidth'($signed({1'b0, even_idx})) - ExpWidth'(MsFrac)) >>> 1;
  end

  // ---------------------------------------------------------------------------
  // 1/sqrt(m) engine
  // ---------------------------------------------------------------------------
  assign eng_start = (state_q == RsStart);

  if (RsqrtImpl <= 1) begin : g_nr
    rmsnorm_rsqrt_nr #(
      .MantFrac     (MantFrac),
      .YFrac        (YFrac),
      .SeedImpl     (RsqrtImpl),
      .LutAddrWidth (LutAddrWidth),
      .NrIters      (NrIters)
    ) u_eng (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .start_i (eng_start),
      .mant_i  (mant_in_q),
      .valid_o (eng_valid),
      .y_o     (eng_y)
    );
  end else if (RsqrtImpl == 2) begin : g_pwl
    rmsnorm_rsqrt_pwl_eng #(
      .MantFrac     (MantFrac),
      .YFrac        (YFrac),
      .PwlAddrWidth (PwlAddrWidth),
      .C1Frac       (PwlC1Frac)
    ) u_eng (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .start_i (eng_start),
      .mant_i  (mant_in_q),
      .valid_o (eng_valid),
      .y_o     (eng_y)
    );
  end else begin : g_serial
    rmsnorm_rsqrt_serial #(
      .MantFrac (MantFrac),
      .YFrac    (YFrac)
    ) u_eng (
      .clk_i   (clk_i),
      .rst_ni  (rst_ni),
      .start_i (eng_start),
      .mant_i  (mant_in_q),
      .valid_o (eng_valid),
      .y_o     (eng_y)
    );
  end

  // ---------------------------------------------------------------------------
  // Control
  // ---------------------------------------------------------------------------
  always_comb begin
    state_d = state_q;
    case (state_q)
      RsIdle:  if (start_i) state_d = RsNorm;
      RsNorm:  state_d = RsStart;
      RsStart: state_d = RsWait;
      RsWait:  if (eng_valid) state_d = RsDone;
      RsDone:  state_d = RsIdle;
      default: state_d = RsIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= RsIdle;
      operand_q <= '0;
      zero_q    <= 1'b0;
      mant_in_q <= '0;
      exp_q     <= '0;
      y_q       <= '0;
    end else begin
      state_q <= state_d;
      case (state_q)
        RsIdle: begin
          if (start_i) operand_q <= operand_i;
        end
        RsNorm: begin
          zero_q    <= (operand_q == '0);
          mant_in_q <= mant_norm;
          exp_q     <= exp_norm;
        end
        RsWait: begin
          if (eng_valid) y_q <= eng_y;
        end
        default: ;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  assign busy_o  = (state_q != RsIdle);
  assign valid_o = (state_q == RsDone);
  assign mant_o  = zero_q ? '0 : y_q;
  assign exp_o   = zero_q ? '0 : exp_q;

endmodule : rmsnorm_rsqrt
