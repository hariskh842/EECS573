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
// Algorithm (block-floating-point):
//   1. Normalise: v = m * 2^(2k), m in [1, 4)        (leading-one detect)
//   2. Seed:      y0 = LUT[top LutAddrWidth bits of m]
//   3. Refine:    y  = y * (3 - m*y^2) / 2,  NrIters times (Newton-Raphson)
//   4. r = y * 2^-k
//
// One shared multiplier; each NR iteration takes 3 cycles.
// Latency = 4 + 3*NrIters cycles from start_i to valid_o.
//
// Ablation knobs: MantFrac (mantissa precision), LutAddrWidth (seed accuracy),
//                 NrIters (refinement), YFrac (result precision).
// -----------------------------------------------------------------------------

module rmsnorm_rsqrt #(
  parameter int MsWidth      = 49, // operand width
  parameter int MsFrac       = 16, // operand fraction bits (must be even)
  parameter int MantFrac     = 14, // fraction bits of the normalised mantissa
  parameter int YFrac        = 15, // fraction bits of the result mantissa
  parameter int LutAddrWidth = 6,  // seed LUT index bits (taken from UQ2.MantFrac)
  parameter int NrIters      = 1,  // Newton-Raphson iterations (0 = LUT only)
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
  localparam int MulAWidth = (YWidth > MantWidth) ? YWidth : MantWidth;
  localparam int MulBWidth = YWidth + 1;                       // holds y, y^2, h
  localparam int MulPWidth = MulAWidth + MulBWidth;
  localparam int Y2Width   = YWidth + 1;                       // y^2 (UQ2.YFrac)
  localparam int TWidth    = YWidth + 3;                       // m*y^2 (frac YFrac)
  localparam int IterWidth = (NrIters > 1) ? $clog2(NrIters) : 1;

  localparam logic [YWidth-1:0] YMax  = {YWidth{1'b1}};
  localparam logic [TWidth-1:0] Three = TWidth'(3) << YFrac;

  // ---------------------------------------------------------------------------
  // Elaboration checks
  // ---------------------------------------------------------------------------
`ifndef SYNTHESIS
  initial begin
    if ((MsFrac % 2) != 0) $fatal(1, "rmsnorm_rsqrt: MsFrac must be even");
    if (LutAddrWidth < 2) $fatal(1, "rmsnorm_rsqrt: LutAddrWidth must be >= 2");
    if (LutAddrWidth > MantWidth) $fatal(1, "rmsnorm_rsqrt: LutAddrWidth > MantFrac+2");
    if (NormWidth < MantWidth) $fatal(1, "rmsnorm_rsqrt: MsWidth too small for MantFrac");
  end
`endif

  // ---------------------------------------------------------------------------
  // FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    RsIdle,
    RsNorm,
    RsSeed,
    RsSq,    // y2 = y*y
    RsMul,   // t  = m*y2
    RsUpd,   // y  = y*(3-t)/2
    RsDone
  } rs_state_e;

  rs_state_e state_q, state_d;

  logic [MsWidth-1:0]         operand_q;
  logic                       zero_q;
  logic [MantWidth-1:0]       mant_in_q;  // normalised m, UQ2.MantFrac
  logic signed [ExpWidth-1:0] exp_q;
  logic [YWidth-1:0]          y_q;        // UQ1.YFrac
  logic [Y2Width-1:0]         y2_q;       // UQ2.YFrac
  logic [TWidth-1:0]          t_q;        // frac YFrac
  logic [IterWidth-1:0]       iter_q;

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
  // Seed LUT
  // ---------------------------------------------------------------------------
  logic [YWidth-1:0] lut_y;

  rmsnorm_rsqrt_lut #(
    .AddrWidth (LutAddrWidth),
    .DataWidth (YWidth)
  ) u_lut (
    .addr_i (mant_in_q[MantWidth-1 -: LutAddrWidth]),
    .data_o (lut_y)
  );

  // ---------------------------------------------------------------------------
  // Shared multiplier
  // ---------------------------------------------------------------------------
  logic [MulAWidth-1:0] mul_a;
  logic [MulBWidth-1:0] mul_b;
  logic [MulPWidth-1:0] mul_p;
  logic [MulBWidth-1:0] h_val;      // 3 - t, frac YFrac
  logic [MulPWidth-1:0] y_upd_full;

  always_comb begin
    h_val = (t_q >= Three) ? '0 : MulBWidth'(Three - t_q);

    mul_a = '0;
    mul_b = '0;
    case (state_q)
      RsSq: begin
        mul_a = MulAWidth'(y_q);
        mul_b = MulBWidth'(y_q);
      end
      RsMul: begin
        mul_a = MulAWidth'(mant_in_q);
        mul_b = MulBWidth'(y2_q);
      end
      RsUpd: begin
        mul_a = MulAWidth'(y_q);
        mul_b = h_val;
      end
      default: ;
    endcase

    mul_p      = MulPWidth'(mul_a) * MulPWidth'(mul_b);
    y_upd_full = mul_p >> (YFrac + 1);
  end

  // ---------------------------------------------------------------------------
  // Next-state logic
  // ---------------------------------------------------------------------------
  logic last_iter;
  assign last_iter = (iter_q == IterWidth'(NrIters - 1));

  always_comb begin
    state_d = state_q;
    case (state_q)
      RsIdle: if (start_i) state_d = RsNorm;
      RsNorm: state_d = RsSeed;
      RsSeed: state_d = (NrIters == 0) ? RsDone : RsSq;
      RsSq:   state_d = RsMul;
      RsMul:  state_d = RsUpd;
      RsUpd:  state_d = last_iter ? RsDone : RsSq;
      RsDone: state_d = RsIdle;
      default: state_d = RsIdle;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= RsIdle;
      operand_q <= '0;
      zero_q    <= 1'b0;
      mant_in_q <= '0;
      exp_q     <= '0;
      y_q       <= '0;
      y2_q      <= '0;
      t_q       <= '0;
      iter_q    <= '0;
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
        RsSeed: begin
          y_q    <= lut_y;
          iter_q <= '0;
        end
        RsSq: begin
          y2_q <= Y2Width'(mul_p >> YFrac);
        end
        RsMul: begin
          t_q <= TWidth'(mul_p >> MantFrac);
        end
        RsUpd: begin
          y_q    <= (y_upd_full > MulPWidth'(YMax)) ? YMax : YWidth'(y_upd_full);
          iter_q <= iter_q + 1'b1;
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
