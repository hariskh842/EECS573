// -----------------------------------------------------------------------------
// Quake-style reciprocal square root, compatible with rmsnorm_rsqrt.
//
// The input is first block-normalised to m in [1,4). Its fixed-point value is
// encoded as an IEEE-754 single precision value, then the classic
// 0x5f3759df - (bits >> 1) seed is applied. NrIters fixed-point Newton steps
// follow (zero selects the unrefined seed).
// The returned exponent uses the same convention as rmsnorm_rsqrt.
// -----------------------------------------------------------------------------

module rmsnorm_rsqrt_quake #(
  parameter int MsWidth      = 49,
  parameter int MsFrac       = 16,
  parameter int MantFrac     = 14,
  parameter int YFrac        = 15,
  parameter int LutAddrWidth = 6,  // retained for interface compatibility
  parameter int NrIters      = 1,
  parameter int ExpWidth     = 8,
  parameter int YWidth       = YFrac + 1
) (
  input  logic                       clk_i,
  input  logic                       rst_ni,
  input  logic                       start_i,
  input  logic [MsWidth-1:0]         operand_i,
  output logic                       busy_o,
  output logic                       valid_o,
  output logic [YWidth-1:0]          mant_o,
  output logic signed [ExpWidth-1:0] exp_o
);

  localparam int MantWidth = MantFrac + 2;
  localparam int NormWidth = MsWidth + 1;
  localparam int IdxWidth  = $clog2(MsWidth);
  localparam int PairWidth = MsWidth + (MsWidth % 2);
  localparam int WorkWidth = MantWidth + 2*YWidth + 8;
  localparam int IterWidth = (NrIters > 0) ? $clog2(NrIters + 1) : 1;

  typedef enum logic [2:0] {Idle, Normalize, Seed, Refine, Done} state_e;
  state_e state_q;

  logic [MsWidth-1:0] operand_q;
  logic zero_q;
  logic [MantWidth-1:0] m_q;
  logic signed [ExpWidth-1:0] exp_q;
  logic [YWidth-1:0] y_q;
  logic [IterWidth-1:0] iter_q;

  function automatic logic [IdxWidth-1:0] msb_pair_index(input logic [PairWidth-1:0] val);
    msb_pair_index = '0;
    for (int i = 0; i < PairWidth; i += 2)
      if (val[i] | val[i+1]) msb_pair_index = IdxWidth'(i);
  endfunction

  logic [IdxWidth-1:0] even_idx, norm_shamt;
  logic [MantWidth-1:0] mant_norm;
  logic signed [ExpWidth-1:0] exp_norm;
  logic [30:0] float_bits_hi;
  logic [30:0] quake_seed_bits;
  logic [21:0] float_frac_hi;
  logic [7:0] seed_exp;
  logic [23:0] seed_sig;
  logic [YWidth-1:0] seed_y;

  generate
    if (MantFrac <= 22) begin : gen_float_frac_pad
      assign float_frac_hi = 22'(mant_norm[MantFrac-1:0]) << (22-MantFrac);
    end else begin : gen_float_frac_truncate
      assign float_frac_hi = mant_norm[MantFrac-1 -: 22];
    end
  endgenerate

  always_comb begin
    even_idx   = msb_pair_index(PairWidth'(operand_q));
    norm_shamt = IdxWidth'(MsWidth - 1) - even_idx;
    mant_norm  = MantWidth'(({1'b0, operand_q} << norm_shamt) >> (NormWidth - MantWidth));
    exp_norm   = (ExpWidth'($signed({1'b0, even_idx})) - ExpWidth'(MsFrac)) >>> 1;
  end

  always_comb begin
    // m is in [1,4): exponent is 127 or 128 and its fraction is exact to
    // MantFrac bits (zero padded or truncated to the IEEE single fraction).
    float_bits_hi = {1'b0,
                     (mant_norm[MantWidth-1] ? 8'd128 : 8'd127),
                     float_frac_hi};
    quake_seed_bits = 31'h5f3759df - float_bits_hi;

    seed_exp = quake_seed_bits[30:23];
    seed_sig = {1'b1, quake_seed_bits[22:0]};
    seed_y = '0;
    // Convert the positive seed float to UQ1.YFrac. The seed is in [0.5,1].
    if (seed_exp != 0) begin
      if (int'(seed_exp) - 127 - 23 + YFrac >= 0)
        seed_y = YWidth'(seed_sig << (int'(seed_exp) - 127 - 23 + YFrac));
      else
        seed_y = YWidth'(seed_sig >> (-(int'(seed_exp) - 127 - 23 + YFrac)));
    end
  end

  logic [WorkWidth-1:0] y_sq_full, m_y_sq_full, y_new_full;
  logic [YWidth:0] y_sq_q;
  logic [YWidth+2:0] my_sq_q;
  logic [YWidth+1:0] h_q;
  logic [YWidth-1:0] y_new;
  always_comb begin
    y_sq_full  = WorkWidth'(y_q) * WorkWidth'(y_q);
    y_sq_q     = (YWidth+1)'(y_sq_full >> YFrac);
    m_y_sq_full = WorkWidth'(m_q) * WorkWidth'(y_sq_q);
    my_sq_q    = (YWidth+3)'(m_y_sq_full >> MantFrac);
    // h = 1.5 - 0.5*m*y^2, represented with YFrac fractional bits.
    h_q        = (YWidth+2)'(3 << (YFrac-1)) - (YWidth+2)'(my_sq_q >> 1);
    y_new_full = WorkWidth'(y_q) * WorkWidth'(h_q);
    y_new      = YWidth'(y_new_full >> YFrac);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= Idle;
      operand_q <= '0;
      zero_q    <= 1'b0;
      m_q       <= '0;
      exp_q     <= '0;
      y_q       <= '0;
      iter_q    <= '0;
    end else begin
      case (state_q)
        Idle: if (start_i) begin operand_q <= operand_i; state_q <= Normalize; end
        Normalize: begin
          zero_q <= (operand_q == '0);
          m_q    <= mant_norm;
          exp_q  <= exp_norm;
          state_q <= Seed;
        end
        Seed: begin
          y_q    <= seed_y;
          iter_q <= '0;
          if (NrIters == 0) state_q <= Done;
          else              state_q <= Refine;
        end
        Refine: begin
          y_q    <= y_new;
          iter_q <= iter_q + 1'b1;
          if (iter_q == IterWidth'(NrIters - 1)) state_q <= Done;
          else                                  state_q <= Refine;
        end
        Done: state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end

  assign busy_o  = (state_q != Idle);
  assign valid_o = (state_q == Done);
  assign mant_o  = zero_q ? '0 : y_q;
  assign exp_o   = zero_q ? '0 : exp_q;

`ifndef SYNTHESIS
  initial begin
    if ((MsFrac % 2) != 0) $fatal(1, "rmsnorm_rsqrt_quake: MsFrac must be even");
    if (MantFrac < 2) $fatal(1, "rmsnorm_rsqrt_quake: MantFrac must be >= 2");
    if (YFrac < 2) $fatal(1, "rmsnorm_rsqrt_quake: YFrac must be >= 2");
    if (LutAddrWidth < 2) $fatal(1, "rmsnorm_rsqrt_quake: LutAddrWidth must be >= 2");
    if (NrIters < 0) $fatal(1, "rmsnorm_rsqrt_quake: NrIters must be >= 0");
    if (NormWidth < MantWidth) $fatal(1, "rmsnorm_rsqrt_quake: MsWidth too small for MantFrac");
  end
`endif

endmodule : rmsnorm_rsqrt_quake
