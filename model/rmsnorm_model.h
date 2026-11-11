// -----------------------------------------------------------------------------
// rmsnorm_model.h
//
// 1) Bit-exact fixed-point model of rmsnorm_core (must match RTL exactly).
// 2) Double-precision reference RMSNorm (the "ideal" answer).
// 3) Error metrics used for the ablation study.
//
// Every arithmetic step below has a matching line in the RTL; keep them in
// lock-step when changing the hardware.
// -----------------------------------------------------------------------------
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <stdexcept>
#include <vector>

#include "rmsnorm_cfg.h"
#include "rmsnorm_rsqrt_lut.h"

static_assert(kRsqrtLutAddrWidth == CFG_LUT_ADDR_WIDTH, "LUT header out of date (LUT_ADDR_WIDTH)");
static_assert(kRsqrtLutYFrac == CFG_Y_FRAC, "LUT header out of date (Y_FRAC)");

namespace rmsnorm {

using u128 = unsigned __int128;

// ---------------------------------------------------------------------------
// Host-side helpers (what the driver writes into the registers)
// ---------------------------------------------------------------------------

// INV_LEN register: round(2^31 / N), UQ1.31
inline uint32_t inv_len_q(uint32_t n) {
  return static_cast<uint32_t>(((uint64_t{1} << RmsCfg::kInvLenFrac) + n / 2) / n);
}

// EPS register: eps_real expressed in units of (x_int)^2 with ms_frac fraction bits
inline uint32_t eps_q(double eps_real, const RmsCfg& c) {
  double v = eps_real * std::ldexp(1.0, 2 * c.in_frac + c.ms_frac);
  v = std::floor(v + 0.5);
  if (v < 0) v = 0;
  if (v > 4294967295.0) v = 4294967295.0;
  return static_cast<uint32_t>(v);
}

inline int64_t sat_signed(int64_t v, int width) {
  const int64_t hi = (int64_t{1} << (width - 1)) - 1;
  const int64_t lo = -(int64_t{1} << (width - 1));
  return std::min(hi, std::max(lo, v));
}

inline int64_t mask_signed(int64_t v, int width) {  // wrap to two's complement width
  const uint64_t m = (width >= 64) ? ~uint64_t{0} : ((uint64_t{1} << width) - 1);
  uint64_t u = static_cast<uint64_t>(v) & m;
  if (width < 64 && (u >> (width - 1)) & 1) u |= ~m;
  return static_cast<int64_t>(u);
}

// ---------------------------------------------------------------------------
// Bit-exact rsqrt (mirrors rmsnorm_rsqrt.sv)
// ---------------------------------------------------------------------------
struct RsqrtOut {
  uint32_t mant;  // UQ1.y_frac
  int32_t  exp;   // r = mant * 2^-y_frac * 2^-exp
  bool     zero;
};

inline RsqrtOut rsqrt_fixed(uint64_t u, const RmsCfg& c) {
  if (u == 0) return {0, 0, true};

  const int msb      = 63 - __builtin_clzll(u);
  const int even_idx = msb & ~1;
  const int k        = (even_idx - c.ms_frac) / 2;  // exact, both even

  // m = floor(u * 2^(mant_frac - even_idx)), UQ2.mant_frac in [1, 4)
  uint64_t m = (even_idx >= c.mant_frac) ? (u >> (even_idx - c.mant_frac))
                                          : (u << (c.mant_frac - even_idx));

  const uint32_t idx = static_cast<uint32_t>(m >> (c.mant_width() - c.lut_addr_width));
  uint64_t y = kRsqrtLut[idx];

  const uint64_t y_max = (uint64_t{1} << c.y_width()) - 1;
  const uint64_t three = uint64_t{3} << c.y_frac;
  for (int it = 0; it < c.nr_iters; ++it) {
    const uint64_t y2 = (y * y) >> c.y_frac;              // RsSq
    const uint64_t t  = (m * y2) >> c.mant_frac;          // RsMul
    const uint64_t h  = (t >= three) ? 0 : (three - t);   // h_val
    const uint64_t yn = (y * h) >> (c.y_frac + 1);        // RsUpd
    y = std::min(yn, y_max);
  }
  return {static_cast<uint32_t>(y), k, false};
}

// Quake-style alternative with the same fixed-point interface as rsqrt_fixed.
// The normalised input is encoded as IEEE-754 single precision, the classic
// 0x5f3759df seed is applied, and c.nr_iters fixed-point Newton steps follow.
inline RsqrtOut rsqrt_quake_fixed(uint64_t u, const RmsCfg& c) {
  if (u == 0) return {0, 0, true};

  const int msb      = 63 - __builtin_clzll(u);
  const int even_idx = msb & ~1;
  const int k        = (even_idx - c.ms_frac) / 2;

  // m is UQ2.mant_frac, normalised to [1,4), as in the RTL.
  const uint64_t m = (even_idx >= c.mant_frac) ? (u >> (even_idx - c.mant_frac))
                                                : (u << (c.mant_frac - even_idx));
  uint32_t x_bits = (m & (uint64_t{1} << (c.mant_frac + 1)))
                        ? (uint32_t{128} << 23) : (uint32_t{127} << 23);
  const uint64_t frac_mask = (uint64_t{1} << c.mant_frac) - 1;
  const uint32_t frac = (c.mant_frac <= 23)
                            ? static_cast<uint32_t>((m & frac_mask) << (23 - c.mant_frac))
                            : static_cast<uint32_t>((m & frac_mask) >> (c.mant_frac - 23));
  x_bits |= frac;
  const uint32_t seed_bits = 0x5f3759dfu - (x_bits >> 1);

  const int seed_exp = static_cast<int>((seed_bits >> 23) & 0xff) - 127;
  const uint64_t seed_sig = (uint64_t{1} << 23) | (seed_bits & 0x7fffffu);
  const int seed_shift = seed_exp - 23 + c.y_frac;
  uint64_t y = (seed_shift >= 0) ? (seed_sig << seed_shift) : (seed_sig >> -seed_shift);

  const uint64_t y_max = (uint64_t{1} << c.y_width()) - 1;
  const uint64_t three = uint64_t{3} << c.y_frac;
  for (int it = 0; it < c.nr_iters; ++it) {
    const uint64_t y2 = static_cast<uint64_t>((static_cast<u128>(y) * y) >> c.y_frac);
    const uint64_t t = static_cast<uint64_t>((static_cast<u128>(m) * y2) >> c.mant_frac);
    const uint64_t h = (uint64_t{3} << (c.y_frac - 1)) - (t >> 1);
    const uint64_t yn = static_cast<uint64_t>((static_cast<u128>(y) * h) >> c.y_frac);
    y = std::min(yn, y_max);
  }
  return {static_cast<uint32_t>(y), k, false};
}

using RsqrtFn = RsqrtOut (*)(uint64_t, const RmsCfg&);

// ---------------------------------------------------------------------------
// Bit-exact RMSNorm of one row (mirrors rmsnorm_core.sv)
// ---------------------------------------------------------------------------
struct RowTrace {      // intermediate values, handy for debug / ablation
  uint64_t acc  = 0;
  uint64_t ms   = 0;
  RsqrtOut rs   = {0, 0, true};
  int      shift = 0;
};

inline std::vector<int32_t> rmsnorm_fixed(const std::vector<int32_t>& x,
                                          const std::vector<int32_t>& gamma,
                                          uint32_t inv_len, uint32_t eps,
                                          const RmsCfg& c, RowTrace* trace = nullptr,
#if CFG_RSQRT_QUAKE
                                          RsqrtFn rsqrt_fn = rsqrt_quake_fixed) {
#else
                                          RsqrtFn rsqrt_fn = rsqrt_fixed) {
#endif
  RowTrace tr;
  for (int32_t xi : x) tr.acc += static_cast<uint64_t>(int64_t{xi} * int64_t{xi});

  const u128 prod = static_cast<u128>(tr.acc) * inv_len;
  const uint64_t ms_mask = (uint64_t{1} << c.ms_width()) - 1;
  tr.ms = (static_cast<uint64_t>(prod >> (RmsCfg::kInvLenFrac - c.ms_frac)) + eps) & ms_mask;

  tr.rs    = rsqrt_fn(tr.ms, c);
  tr.shift = c.shift_base() + tr.rs.exp;
  if (tr.shift < 1) throw std::runtime_error("model: non-positive output shift");

  std::vector<int32_t> y(x.size());
  for (size_t i = 0; i < x.size(); ++i) {
    const int64_t p1  = int64_t{x[i]} * int64_t{tr.rs.mant};
    const int64_t p2  = p1 * int64_t{gamma[i]};
    const int64_t rnd = (p2 + (int64_t{1} << (tr.shift - 1))) >> tr.shift;  // arithmetic
    y[i] = static_cast<int32_t>(sat_signed(rnd, c.out_width));
  }
  if (trace) *trace = tr;
  return y;
}

// ---------------------------------------------------------------------------
// Double-precision reference
// ---------------------------------------------------------------------------
inline std::vector<double> rmsnorm_ref(const std::vector<int32_t>& x,
                                       const std::vector<int32_t>& gamma,
                                       double eps_real, const RmsCfg& c) {
  const double sx = std::ldexp(1.0, -c.in_frac);
  const double sg = std::ldexp(1.0, -c.gamma_frac);
  double ss = 0.0;
  for (int32_t xi : x) ss += (xi * sx) * (xi * sx);
  const double denom = std::sqrt(ss / static_cast<double>(x.size()) + eps_real);
  std::vector<double> y(x.size());
  for (size_t i = 0; i < x.size(); ++i)
    y[i] = (denom == 0.0) ? 0.0 : (x[i] * sx) / denom * (gamma[i] * sg);
  return y;
}

// ---------------------------------------------------------------------------
// Error metrics (in output LSBs, i.e. units of 2^-out_frac)
// ---------------------------------------------------------------------------
struct ErrStats {
  uint64_t n          = 0;
  uint64_t n_sat_ref  = 0;   // reference outside representable range (excluded)
  double   max_abs    = 0.0;
  double   sum_sq_err = 0.0;
  double   sum_sq_ref = 0.0;
  double   sum_err    = 0.0;

  void add(int32_t y_hw, double y_ref, const RmsCfg& c) {
    const double lsb   = std::ldexp(1.0, -c.out_frac);
    const double y_max = std::ldexp(1.0, c.out_width - 1) - 1.0;
    const double ref_q = y_ref / lsb;                     // reference in LSB units
    if (ref_q > y_max + 0.5 || ref_q < -y_max - 1.5) { ++n_sat_ref; return; }
    const double e = static_cast<double>(y_hw) - ref_q;
    ++n;
    max_abs = std::max(max_abs, std::fabs(e));
    sum_sq_err += e * e;
    sum_sq_ref += ref_q * ref_q;
    sum_err += e;
  }
  void merge(const ErrStats& o) {
    n += o.n; n_sat_ref += o.n_sat_ref; max_abs = std::max(max_abs, o.max_abs);
    sum_sq_err += o.sum_sq_err; sum_sq_ref += o.sum_sq_ref; sum_err += o.sum_err;
  }
  double rmse() const { return n ? std::sqrt(sum_sq_err / n) : 0.0; }
  double bias() const { return n ? sum_err / n : 0.0; }
  double snr_db() const {
    if (sum_sq_err == 0.0) return std::numeric_limits<double>::infinity();
    return 10.0 * std::log10(sum_sq_ref / sum_sq_err);
  }
};

}  // namespace rmsnorm
