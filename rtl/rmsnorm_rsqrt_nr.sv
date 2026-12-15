// -----------------------------------------------------------------------------
// rmsnorm_rsqrt_nr.sv
//
// 1/sqrt(m) engine: seed + Newton-Raphson refinement.
//
//   mant_i : m, UQ2.MantFrac in [1, 4)   (held stable while busy)
//   y_o    : y ~= 1/sqrt(m), UQ1.YFrac
//
// SeedImpl selects the initial estimate:
//   0  LUT   : 2^LutAddrWidth-entry table indexed by the top bits of m
//   1  FISR  : "fast inverse square root" bit trick - m is treated as a
//              pseudo-float (exponent bias 0), y bits = Magic - (m bits >> 1)
//              (exponent bias 2). No table, one subtractor.
//
// Refinement: y <- y*(3 - m*y^2)/2, NrIters times, on ONE shared multiplier
// (3 cycles per iteration). Latency = 2 + 3*NrIters cycles to valid_o.
// -----------------------------------------------------------------------------

module rmsnorm_rsqrt_nr #(
  parameter int MantFrac     = 14,
  parameter int YFrac        = 15,
  parameter int SeedImpl     = 0,
  parameter int LutAddrWidth = 6,
  parameter int NrIters      = 1,
  // Derived - do not override
  parameter int MantWidth    = MantFrac + 2,
  parameter int YWidth       = YFrac + 1
) (
  input  logic                 clk_i,
  input  logic                 rst_ni,
  input  logic                 start_i,
  input  logic [MantWidth-1:0] mant_i,
  output logic                 valid_o,
  output logic [YWidth-1:0]    y_o
);

  // ---------------------------------------------------------------------------
  // Local parameters
  // ---------------------------------------------------------------------------
  localparam int MulAWidth = (YWidth > MantWidth) ? YWidth : MantWidth;
  localparam int MulBWidth = YWidth + 1;                       // holds y, y^2, h
  localparam int MulPWidth = MulAWidth + MulBWidth;
  localparam int Y2Width   = YWidth + 1;                       // y^2 (UQ2.YFrac)
  localparam int TWidth    = YWidth + 3;                       // m*y^2 (frac YFrac)
  localparam int IterWidth = (NrIters > 1) ? $clog2(NrIters) : 1;

  localparam logic [YWidth-1:0] YMax  = {YWidth{1'b1}};
  localparam logic [TWidth-1:0] Three = TWidth'(3) << YFrac;

`ifndef SYNTHESIS
  initial begin
    if (SeedImpl == 0 && (LutAddrWidth < 2 || LutAddrWidth > MantWidth))
      $fatal(1, "rmsnorm_rsqrt_nr: bad LutAddrWidth");
  end
`endif

  // FISR magic = 2^FW * (2 - 1.5*sigma), sigma ~ 0.0450465 (63322/32768 ~= 1.932434),
  // integer-only so RTL and the C++ model agree bit-for-bit.
  function automatic int fisr_magic(input int fw);
    if (fw >= 15) fisr_magic = 63322 << (fw - 15);
    else          fisr_magic = (63322 + (1 << (14 - fw))) >> (15 - fw);
  endfunction

  // ---------------------------------------------------------------------------
  // Seed
  // ---------------------------------------------------------------------------
  logic [YWidth-1:0] seed;

  if (SeedImpl == 0) begin : g_seed_lut
    rmsnorm_rsqrt_lut #(
      .AddrWidth (LutAddrWidth),
      .DataWidth (YWidth)
    ) u_lut (
      .addr_i (mant_i[MantWidth-1 -: LutAddrWidth]),
      .data_o (seed)
    );
  end else begin : g_seed_fisr
    localparam int FW       = MantFrac;
    localparam int ShY      = YFrac - FW - 2;                  // val * 2^ShY -> UQ1.YFrac
    localparam int ValWidth = FW + 3;                          // (1+F) * 2^E', E' <= 1
    localparam int SeedFull = (ShY > 0) ? ValWidth + ShY : ValWidth;
    localparam int MagicW   = FW + 1;
    localparam logic [MagicW-1:0] Magic = MagicW'(fisr_magic(FW));  // < 2^(FW+1)

    logic              e_bit;
    logic [FW-1:0]     f_bits;
    logic [FW:0]       i_bits;
    logic [FW:0]       j_bits;     // {E', F'}, E' in {0,1} (exponent bias 2)
    logic [ValWidth-1:0] val;
    logic [SeedFull-1:0] seed_full;

    always_comb begin
      e_bit  = mant_i[FW+1];                                   // m >= 2
      f_bits = e_bit ? mant_i[FW:1] : mant_i[FW-1:0];          // fraction of m / 2^e
      i_bits = {e_bit, f_bits};
      j_bits = Magic - (i_bits >> 1);
      val    = ValWidth'({1'b1, j_bits[FW-1:0]}) << j_bits[FW];
    end

    if (ShY >= 0) begin : g_shl
      assign seed_full = SeedFull'(val) << ShY;
    end else begin : g_shr
      assign seed_full = SeedFull'(val >> (-ShY));
    end

    assign seed = (seed_full > SeedFull'(YMax)) ? YMax : YWidth'(seed_full);
  end

  // ---------------------------------------------------------------------------
  // FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    NrIdle,
    NrSeed,
    NrSq,    // y2 = y*y
    NrMul,   // t  = m*y2
    NrUpd,   // y  = y*(3-t)/2
    NrDone
  } nr_state_e;

  nr_state_e state_q, state_d;

  logic [YWidth-1:0]    y_q;
  logic [Y2Width-1:0]   y2_q;
  logic [TWidth-1:0]    t_q;
  logic [IterWidth-1:0] iter_q;

  // Shared multiplier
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
      NrSq: begin
        mul_a = MulAWidth'(y_q);
        mul_b = MulBWidth'(y_q);
      end
      NrMul: begin
        mul_a = MulAWidth'(mant_i);
        mul_b = MulBWidth'(y2_q);
      end
      NrUpd: begin
        mul_a = MulAWidth'(y_q);
        mul_b = h_val;
      end
      default: ;
    endcase
    y_upd_full = mul_p >> (YFrac + 1);
  end

  // The multiplier only exists when there is something to refine. With
  // NrIters == 0 the NR states are unreachable, but synthesis cannot prove
  // that through the FSM, so gate the hardware structurally instead.
  if (NrIters > 0) begin : g_mul
    assign mul_p = MulPWidth'(mul_a) * MulPWidth'(mul_b);
  end else begin : g_no_mul
    assign mul_p = '0;
    logic unused_mul;
    assign unused_mul = ^{mul_a, mul_b};
  end

  logic last_iter;
  assign last_iter = (iter_q == IterWidth'(NrIters - 1));

  always_comb begin
    state_d = state_q;
    case (state_q)
      NrIdle: if (start_i) state_d = NrSeed;
      NrSeed: state_d = (NrIters == 0) ? NrDone : NrSq;
      NrSq:   state_d = NrMul;
      NrMul:  state_d = NrUpd;
      NrUpd:  state_d = last_iter ? NrDone : NrSq;
      NrDone: state_d = NrIdle;
      default: state_d = NrIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= NrIdle;
      y_q     <= '0;
      y2_q    <= '0;
      t_q     <= '0;
      iter_q  <= '0;
    end else begin
      state_q <= state_d;
      case (state_q)
        NrSeed: begin
          y_q    <= seed;
          iter_q <= '0;
        end
        NrSq:  y2_q <= Y2Width'(mul_p >> YFrac);
        NrMul: t_q  <= TWidth'(mul_p >> MantFrac);
        NrUpd: begin
          y_q    <= (y_upd_full > MulPWidth'(YMax)) ? YMax : YWidth'(y_upd_full);
          iter_q <= iter_q + 1'b1;
        end
        default: ;
      endcase
    end
  end

  assign valid_o = (state_q == NrDone);
  assign y_o     = y_q;

endmodule : rmsnorm_rsqrt_nr
