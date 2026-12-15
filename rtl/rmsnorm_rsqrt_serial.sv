// -----------------------------------------------------------------------------
// rmsnorm_rsqrt_serial.sv
//
// 1/sqrt(m) engine: bit-serial, multiplier-free (shift/subtract only).
//
//   1. S = floor(sqrt(m) * 2^SF)       restoring digit-recurrence square root,
//                                      one result bit per cycle (SF+1 cycles)
//   2. y = floor(2^(YFrac+SF) / S)     restoring division, one quotient bit
//                                      per cycle (YFrac+1 cycles)
//
// SF = YFrac + 1. Exact floor results; latency = SF + YFrac + 5 cycles.
// Trades latency for area: no multiplier, no table.
// -----------------------------------------------------------------------------

module rmsnorm_rsqrt_serial #(
  parameter int MantFrac  = 14,
  parameter int YFrac     = 15,
  // Derived - do not override
  parameter int MantWidth = MantFrac + 2,
  parameter int YWidth    = YFrac + 1
) (
  input  logic                 clk_i,
  input  logic                 rst_ni,
  input  logic                 start_i,
  input  logic [MantWidth-1:0] mant_i,
  output logic                 valid_o,
  output logic [YWidth-1:0]    y_o
);

  localparam int SF       = YFrac + 1;
  localparam int RadWidth = MantWidth + 2 * SF - MantFrac;   // = 2*SF + 2 (even)
  localparam int RootW    = SF + 1;                          // sqrt result bits
  localparam int RemQW    = SF + 2;                          // sqrt remainder (< 2*root+1)
  localparam int RemW     = RemQW + 2;                       // shifted remainder
  localparam int DRemQW   = SF + 1;                          // division remainder (< S)
  localparam int DRemW    = DRemQW + 1;                      // shifted remainder
  localparam int SqIters  = RadWidth / 2;                    // = SF + 1
  localparam int DivIters = YFrac + 1;
  localparam int CntW     = $clog2(SqIters + DivIters + 1);

`ifndef SYNTHESIS
  initial begin
    if (2 * SF < MantFrac) $fatal(1, "rmsnorm_rsqrt_serial: YFrac too small for MantFrac");
  end
`endif

  typedef enum logic [2:0] {
    SeIdle,
    SeSqrt,
    SeDivInit,
    SeDiv,
    SeDone
  } se_state_e;

  se_state_e state_q, state_d;

  logic [RadWidth-1:0] rad_q;    // radicand, consumed two bits at a time from the top
  logic [RemQW-1:0]    rem_q;
  logic [RootW-1:0]    root_q;
  logic [DRemQW-1:0]   drem_q;
  logic [YWidth-1:0]   quot_q;
  logic [CntW-1:0]     cnt_q;

  // Square-root step
  logic [RemW-1:0] rem_shift;
  logic [RemW-1:0] trial;
  logic            sq_ge;

  always_comb begin
    rem_shift = {rem_q, rad_q[RadWidth-1 -: 2]};
    trial     = RemW'({root_q, 2'b01});   // RootW + 2 = SF + 3 <= RemW
    sq_ge     = (rem_shift >= trial);
  end

  // Division step
  logic [DRemW-1:0] drem_shift;
  logic             dv_ge;

  always_comb begin
    drem_shift = {drem_q, 1'b0};
    dv_ge      = (drem_shift >= DRemW'(root_q));
  end

  always_comb begin
    state_d = state_q;
    case (state_q)
      SeIdle:    if (start_i) state_d = SeSqrt;
      SeSqrt:    if (cnt_q == CntW'(SqIters - 1)) state_d = SeDivInit;
      SeDivInit: state_d = SeDiv;
      SeDiv:     if (cnt_q == CntW'(DivIters - 1)) state_d = SeDone;
      SeDone:    state_d = SeIdle;
      default:   state_d = SeIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= SeIdle;
      rad_q   <= '0;
      rem_q   <= '0;
      root_q  <= '0;
      drem_q  <= '0;
      quot_q  <= '0;
      cnt_q   <= '0;
    end else begin
      state_q <= state_d;
      case (state_q)
        SeIdle: begin
          if (start_i) begin
            rad_q  <= {mant_i, {(2 * SF - MantFrac){1'b0}}};
            rem_q  <= '0;
            root_q <= '0;
            cnt_q  <= '0;
          end
        end
        SeSqrt: begin
          rad_q  <= rad_q << 2;
          rem_q  <= RemQW'(sq_ge ? (rem_shift - trial) : rem_shift);
          root_q <= {root_q[RootW-2:0], sq_ge};
          cnt_q  <= cnt_q + 1'b1;
        end
        SeDivInit: begin
          drem_q <= DRemQW'(1) << (SF - 1);  // 2^(YFrac+SF) >> (YFrac+1)
          quot_q <= '0;
          cnt_q  <= '0;
        end
        SeDiv: begin
          drem_q <= DRemQW'(dv_ge ? (drem_shift - DRemW'(root_q)) : drem_shift);
          quot_q <= {quot_q[YWidth-2:0], dv_ge};
          cnt_q  <= cnt_q + 1'b1;
        end
        default: ;
      endcase
    end
  end

  assign valid_o = (state_q == SeDone);
  assign y_o     = quot_q;

endmodule : rmsnorm_rsqrt_serial
