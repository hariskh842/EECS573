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
static_assert(kRsqrtPwlAddrWidth == CFG_PWL_ADDR_WIDTH, "LUT header out of date (PWL_ADDR_WIDTH)");
static_assert(kRsqrtPwlC1Frac == 16, "LUT header out of date (PWL C1 frac)");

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

// EPS register for an input scaled by 2^shift (x_int = x_real * 2^shift).
inline uint32_t eps_q_shift(double eps_real, int shift, const RmsCfg& c) {
  double v = eps_real * std::ldexp(1.0, 2 * shift + c.ms_frac);
  v = std::floor(v + 0.5);
  if (v < 0) v = 0;
  if (v > 4294967295.0) v = 4294967295.0;
  return static_cast<uint32_t>(v);
}

// Largest input scale shift for which eps * 2^(2s + ms_frac) fits the 32-bit
// EPS register (the host caps its per-row scaling with this).
inline int max_shift_for_eps(double eps_real, const RmsCfg& c) {
  if (eps_real <= 0.0) return 64;
  return static_cast<int>(std::floor((32.0 - c.ms_frac - std::log2(eps_real)) / 2.0)) - 1;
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
// Bit-exact rsqrt (mirrors rmsnorm_rsqrt*.sv)
//
// Common front end: v = u * 2^-ms_frac is normalised to m * 2^(2k) with the
// mantissa m in [1, 4) held as UQ2.mant_frac. One of four engines then
// computes y ~= 1/sqrt(m) as UQ1.y_frac; the result is r = y * 2^-k.
// ---------------------------------------------------------------------------
struct RsqrtOut {
  uint32_t mant;  // UQ1.y_frac
  int32_t  exp;   // r = mant * 2^-y_frac * 2^-exp
  bool     zero;
};

// Newton-Raphson refinement y <- y*(3 - m*y^2)/2  (rmsnorm_rsqrt_nr.sv)
inline uint64_t nr_refine(uint64_t y, uint64_t m, const RmsCfg& c) {
  const uint64_t y_max = (uint64_t{1} << c.y_width()) - 1;
  const uint64_t three = uint64_t{3} << c.y_frac;
  for (int it = 0; it < c.nr_iters; ++it) {
    const uint64_t y2 = (y * y) >> c.y_frac;              // RsSq
    const uint64_t t  = (m * y2) >> c.mant_frac;          // RsMul
    const uint64_t h  = (t >= three) ? 0 : (three - t);   // h_val
    const uint64_t yn = (y * h) >> (c.y_frac + 1);        // RsUpd
    y = std::min(yn, y_max);
  }
  return y;
}

// Fast-inverse-sqrt magic constant: 2^FW * (2 - 1.5*sigma), sigma ~ 0.0450465,
// computed with integers only (63322/32768 ~= 1.932434) so RTL and model agree.
inline uint64_t fisr_magic(int fw) {
  return fw >= 15 ? (uint64_t{63322} << (fw - 15)) : ((uint64_t{63322} + (uint64_t{1} << (14 - fw))) >> (15 - fw));
}

// Seed by the "fast inverse square root" bit trick on a bias-0 pseudo-float.
inline uint64_t fisr_seed(uint64_t m, const RmsCfg& c) {
  const int fw = c.mant_frac;
  const uint64_t fmask = (uint64_t{1} << fw) - 1;
  const uint64_t e = (m >> (fw + 1)) & 1;                       // m >= 2
  const uint64_t f = e ? ((m >> 1) & fmask) : (m & fmask);       // fraction of m / 2^e
  const uint64_t i_bits = (e << fw) | f;
  const uint64_t j = fisr_magic(fw) - (i_bits >> 1);            // y bits, exponent bias 2
  const uint64_t ey = j >> fw;
  const uint64_t fy = j & fmask;
  const uint64_t val = ((uint64_t{1} << fw) | fy) << ey;        // (1+F) * 2^E'
  const int sh = c.y_frac - fw - 2;                             // * 2^(y_frac - fw - 2)
  const uint64_t y = sh >= 0 ? (val << sh) : (val >> (-sh));
  return std::min(y, (uint64_t{1} << c.y_width()) - 1);
}

// Piecewise-linear 1/sqrt(m): y = c0[i] - c1[i]*dm  (rmsnorm_rsqrt_pwl_eng.sv)
inline uint64_t pwl_eval(uint64_t m, const RmsCfg& c) {
  const int lo_bits = c.mant_width() - c.pwl_addr_width;
  const uint32_t idx = static_cast<uint32_t>(m >> lo_bits);
  const uint64_t dm = m & ((uint64_t{1} << lo_bits) - 1);
  const uint64_t corr = (uint64_t{kRsqrtPwlC1[idx]} * dm) >> (c.mant_frac + RmsCfg::kPwlC1Frac - c.y_frac);
  const uint64_t c0 = kRsqrtPwlC0[idx];
  return corr >= c0 ? 0 : c0 - corr;
}

// Bit-serial: S = floor(sqrt(m) * 2^sf), y = floor(2^(y_frac+sf) / S), sf = y_frac+1
inline uint64_t isqrt_u64(uint64_t r) {
  uint64_t root = 0, rem = 0;
  for (int i = 62; i >= 0; i -= 2) {           // digit recurrence, exact floor
    rem = (rem << 2) | ((r >> i) & 3);
    const uint64_t trial = (root << 2) | 1;
    if (rem >= trial) { rem -= trial; root = (root << 1) | 1; } else { root <<= 1; }
  }
  return root;
}
inline uint64_t serial_eval(uint64_t m, const RmsCfg& c) {
  const int sf = c.y_frac + 1;
  const uint64_t r = m << (2 * sf - c.mant_frac);
  const uint64_t s = isqrt_u64(r);
  const uint64_t y = (uint64_t{1} << (c.y_frac + sf)) / s;
  return std::min(y, (uint64_t{1} << c.y_width()) - 1);
}

inline RsqrtOut rsqrt_fixed(uint64_t u, const RmsCfg& c) {
  if (u == 0) return {0, 0, true};

  const int msb      = 63 - __builtin_clzll(u);
  const int even_idx = msb & ~1;
  const int k        = (even_idx - c.ms_frac) / 2;  // exact, both even

  // m = floor(u * 2^(mant_frac - even_idx)), UQ2.mant_frac in [1, 4)
  const uint64_t m = (even_idx >= c.mant_frac) ? (u >> (even_idx - c.mant_frac))
                                                : (u << (c.mant_frac - even_idx));
  uint64_t y = 0;
  switch (c.rsqrt_impl) {
    case 0: y = nr_refine(kRsqrtLut[m >> (c.mant_width() - c.lut_addr_width)], m, c); break;
    case 1: y = nr_refine(fisr_seed(m, c), m, c); break;
    case 2: y = pwl_eval(m, c); break;
    case 3: y = serial_eval(m, c); break;
    default: throw std::runtime_error("model: bad rsqrt_impl");
  }
  return {static_cast<uint32_t>(y), k, false};
}

// 1/sqrt of a normalised mantissa only (for characterising the engines)
inline uint64_t rsqrt_mant(uint64_t m, const RmsCfg& c) {
  switch (c.rsqrt_impl) {
    case 0: return nr_refine(kRsqrtLut[m >> (c.mant_width() - c.lut_addr_width)], m, c);
    case 1: return nr_refine(fisr_seed(m, c), m, c);
    case 2: return pwl_eval(m, c);
    default: return serial_eval(m, c);
  }
}

// ---------------------------------------------------------------------------
// Bit-exact RMSNorm of one row (mirrors rmsnorm_core.sv)
// ---------------------------------------------------------------------------
struct RowTrace {      // intermediate values, handy for debug / ablation
  uint64_t acc  = 0;
  uint64_t ms   = 0;
  RsqrtOut rs   = {0, 0, true};
  int      shift = 0;
};

// Square input: optionally drop sq_drop LSBs with round-half-up first.
inline int64_t sq_operand(int32_t x, const RmsCfg& c) {
  if (c.sq_drop == 0) return x;
  return (int64_t{x} + (int64_t{1} << (c.sq_drop - 1))) >> c.sq_drop;  // arithmetic
}

// inv_len must be inv_len_q(stat.count(x.size())) - that is what the host writes.
// gamma is ignored when gamma_en == 0 (implicit gamma = 1.0).
inline std::vector<int32_t> rmsnorm_fixed(const std::vector<int32_t>& x,
                                          const std::vector<int32_t>& gamma,
                                          uint32_t inv_len, uint32_t eps,
                                          const RmsCfg& c, RowTrace* trace = nullptr,
                                          const StatCfg& stat = StatCfg{}) {
  RowTrace tr;
  for (size_t i = 0; i < x.size(); ++i) {
    if (!stat.included(static_cast<int>(i))) continue;
    const int64_t xs = sq_operand(x[i], c);
    tr.acc += static_cast<uint64_t>(xs * xs);
  }

  const u128 prod = static_cast<u128>(tr.acc) * inv_len;
  const uint64_t ms_mask = (uint64_t{1} << c.ms_width()) - 1;
  tr.ms = (static_cast<uint64_t>(prod >> c.mean_shift()) + eps) & ms_mask;

  tr.rs    = rsqrt_fixed(tr.ms, c);
  tr.shift = c.shift_base() + tr.rs.exp;
  if (tr.shift < 1) throw std::runtime_error("model: non-positive output shift");

  const int64_t g_one = int64_t{1} << c.gamma_frac;
  std::vector<int32_t> y(x.size());
  for (size_t i = 0; i < x.size(); ++i) {
    const int64_t g   = c.gamma_en ? int64_t{gamma[i]} : g_one;
    const int64_t p1  = int64_t{x[i]} * int64_t{tr.rs.mant};
    const int64_t p2  = p1 * g;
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

// Reference from real-valued (unquantised) activations: includes the input
// quantisation error, i.e. the end-to-end error of the fixed-point datapath.
inline std::vector<double> rmsnorm_ref_real(const std::vector<double>& x, const std::vector<int32_t>& gamma,
                                            double eps_real, const RmsCfg& c) {
  const double sg = std::ldexp(1.0, -c.gamma_frac);
  double ss = 0.0;
  for (double v : x) ss += v * v;
  const double denom = std::sqrt(ss / static_cast<double>(x.size()) + eps_real);
  std::vector<double> y(x.size());
  for (size_t i = 0; i < x.size(); ++i) y[i] = (denom == 0.0) ? 0.0 : x[i] / denom * (gamma[i] * sg);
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
