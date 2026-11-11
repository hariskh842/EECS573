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
#ifndef CFG_RSQRT_QUAKE
#define CFG_RSQRT_QUAKE 0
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

  // Derived (mirror the RTL localparams)
  static constexpr int kInvLenFrac = 31;
  int y_width() const { return y_frac + 1; }
  int mant_width() const { return mant_frac + 2; }
  int ms_width() const { return 2 * data_width + ms_frac + 1; }
  int shift_base() const { return y_frac + gamma_frac - out_frac; }
};
