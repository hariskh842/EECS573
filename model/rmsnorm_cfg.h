// -----------------------------------------------------------------------------
// rmsnorm_cfg.h
//
// Build-time configuration shared by the golden model and the testbench.
// Values come from the Makefile (-DCFG_xxx) so they always match the -G
// parameters handed to Verilator.
// -----------------------------------------------------------------------------
#pragma once

#ifndef CFG_DATA_WIDTH
#define CFG_DATA_WIDTH 16
#endif
#ifndef CFG_GAMMA_WIDTH
#define CFG_GAMMA_WIDTH 16
#endif
#ifndef CFG_GAMMA_FRAC
#define CFG_GAMMA_FRAC 12
#endif
#ifndef CFG_OUT_WIDTH
#define CFG_OUT_WIDTH 16
#endif
#ifndef CFG_OUT_FRAC
#define CFG_OUT_FRAC 10
#endif
#ifndef CFG_MAX_LEN
#define CFG_MAX_LEN 1024
#endif
#ifndef CFG_MS_FRAC
#define CFG_MS_FRAC 16
#endif
#ifndef CFG_MANT_FRAC
#define CFG_MANT_FRAC 14
#endif
#ifndef CFG_Y_FRAC
#define CFG_Y_FRAC 15
#endif
#ifndef CFG_LUT_ADDR_WIDTH
#define CFG_LUT_ADDR_WIDTH 6
#endif
#ifndef CFG_NR_ITERS
#define CFG_NR_ITERS 1
#endif
// ---- design-space (ablation) knobs ----------------------------------------
// RSQRT_IMPL: 0 = LUT seed + Newton-Raphson, 1 = fast-inverse-sqrt seed + NR,
//             2 = piecewise-linear (no NR), 3 = bit-serial sqrt + division
#ifndef CFG_RSQRT_IMPL
#define CFG_RSQRT_IMPL 0
#endif
#ifndef CFG_PWL_ADDR_WIDTH
#define CFG_PWL_ADDR_WIDTH 5
#endif
#ifndef CFG_GAMMA_EN       // 0 = gamma folded into the next layer (no gamma mem/mult)
#define CFG_GAMMA_EN 1
#endif
#ifndef CFG_LANES          // elements per cycle (power of two)
#define CFG_LANES 1
#endif
#ifndef CFG_NUM_BUFS       // 1 = load/normalize serialized, 2 = double-buffered overlap
#define CFG_NUM_BUFS 1
#endif
#ifndef CFG_SQ_DROP        // LSBs dropped (rounded) from x before squaring
#define CFG_SQ_DROP 0
#endif

// Host-side interpretation of the integer input: x_real = x_int * 2^-IN_FRAC.
// Not a hardware parameter (RMSNorm is scale invariant); only affects how the
// host converts a real-valued epsilon into the EPS register.
#ifndef CFG_IN_FRAC
#define CFG_IN_FRAC 8
#endif

struct RmsCfg {
  int data_width     = CFG_DATA_WIDTH;
  int gamma_width    = CFG_GAMMA_WIDTH;
  int gamma_frac     = CFG_GAMMA_FRAC;
  int out_width      = CFG_OUT_WIDTH;
  int out_frac       = CFG_OUT_FRAC;
  int max_len        = CFG_MAX_LEN;
  int ms_frac        = CFG_MS_FRAC;
  int mant_frac      = CFG_MANT_FRAC;
  int y_frac         = CFG_Y_FRAC;
  int lut_addr_width = CFG_LUT_ADDR_WIDTH;
  int nr_iters       = CFG_NR_ITERS;
  int in_frac        = CFG_IN_FRAC;
  int rsqrt_impl     = CFG_RSQRT_IMPL;
  int pwl_addr_width = CFG_PWL_ADDR_WIDTH;
  int gamma_en       = CFG_GAMMA_EN;
  int lanes          = CFG_LANES;
  int num_bufs       = CFG_NUM_BUFS;
  int sq_drop        = CFG_SQ_DROP;

  // Derived (mirror the RTL localparams)
  static constexpr int kInvLenFrac = 31;
  int y_width() const { return y_frac + 1; }
  int mant_width() const { return mant_frac + 2; }
  int ms_width() const { return 2 * data_width + ms_frac + 1; }
  int shift_base() const { return y_frac + gamma_frac - out_frac; }
  int mean_shift() const { return kInvLenFrac - ms_frac - 2 * sq_drop; }
  static constexpr int kPwlC1Frac = 16;
};

// Runtime statistics configuration (STAT_CFG / STAT_LEN registers).
// Element i contributes to the mean square iff
//   (stat_len == 0 || i < stat_len) && (i % 2^stride_log2 == 0)
struct StatCfg {
  int stride_log2 = 0;   // 0 = every element
  int stat_len    = 0;   // 0 = whole vector (partial RMSNorm otherwise)
  bool included(int i) const {
    return (stat_len == 0 || i < stat_len) && ((i & ((1 << stride_log2) - 1)) == 0);
  }
  int count(int n) const {
    int c = 0;
    for (int i = 0; i < n; ++i) c += included(i);
    return c;
  }
};

inline const char* rsqrt_impl_name(int impl) {
  switch (impl) {
    case 0: return "lut_nr";
    case 1: return "fisr_nr";
    case 2: return "pwl";
    case 3: return "serial";
  }
  return "?";
}
