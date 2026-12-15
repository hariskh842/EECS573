// -----------------------------------------------------------------------------
// rmsnorm_stimulus.h
//
// Input-vector generators shared by the standalone model sweep and the RTL
// testbench. Distributions are chosen to stress different parts of the unit:
//   uniform    : flat activations
//   gauss      : typical post-residual activations
//   outlier    : LLM-style activations with a few large channels (stress the
//                accumulator / mean-square dynamic range and output saturation)
//   tiny       : very small magnitudes (eps dominates, stresses rsqrt range)
// -----------------------------------------------------------------------------
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <random>
#include <string>
#include <vector>

#include "rmsnorm_cfg.h"

namespace rmsnorm {

enum class Dist { Uniform, Gauss, Outlier, Tiny };

inline const char* dist_name(Dist d) {
  switch (d) {
    case Dist::Uniform: return "uniform";
    case Dist::Gauss:   return "gauss";
    case Dist::Outlier: return "outlier";
    case Dist::Tiny:    return "tiny";
  }
  return "?";
}

inline int32_t quantize(double v, int frac, int width) {
  const double hi = std::ldexp(1.0, width - 1) - 1.0;
  const double lo = -std::ldexp(1.0, width - 1);
  double q = std::floor(v * std::ldexp(1.0, frac) + 0.5);
  q = std::min(hi, std::max(lo, q));
  return static_cast<int32_t>(q);
}

// Real-valued activations (before input quantisation).
inline std::vector<double> gen_row_real(std::mt19937_64& rng, int len, Dist d) {
  std::normal_distribution<double> nrm(0.0, 1.0);
  std::uniform_real_distribution<double> uni(-1.0, 1.0);
  std::vector<double> x(len);
  // Fixed outlier channels (as in real LLMs, outliers sit in specific dims)
  for (int i = 0; i < len; ++i) {
    switch (d) {
      case Dist::Uniform: x[i] = 4.0 * uni(rng); break;
      case Dist::Gauss:   x[i] = 1.5 * nrm(rng); break;
      case Dist::Outlier: x[i] = nrm(rng) * ((i % 97 == 13) ? 60.0 : 0.8); break;
      case Dist::Tiny:    x[i] = 0.02 * nrm(rng); break;
    }
  }
  return x;
}

inline std::vector<int32_t> quantize_row(const std::vector<double>& xr, const RmsCfg& c) {
  std::vector<int32_t> x(xr.size());
  for (size_t i = 0; i < xr.size(); ++i) x[i] = quantize(xr[i], c.in_frac, c.data_width);
  return x;
}

// Host-side per-row power-of-two scaling (block floating point): the largest
// shift s such that max|x| * 2^s still fits in data_width bits. RMSNorm output
// is invariant to this scale; only eps must be scaled by 2^(2s) as well.
inline int row_scale_shift(const std::vector<double>& xr, int data_width) {
  double mx = 0.0;
  for (double v : xr) mx = std::max(mx, std::fabs(v));
  if (mx == 0.0) return 0;
  const double lim = std::ldexp(1.0, data_width - 1) - 1.0;
  int s = static_cast<int>(std::floor(std::log2(lim / mx)));
  while (std::floor(mx * std::ldexp(1.0, s) + 0.5) > lim) --s;
  return s;
}

inline std::vector<int32_t> quantize_row_shift(const std::vector<double>& xr, int s, const RmsCfg& c) {
  std::vector<int32_t> x(xr.size());
  for (size_t i = 0; i < xr.size(); ++i) x[i] = quantize(xr[i], s, c.data_width);
  return x;
}

// Real-valued activations quantised with in_frac fraction bits.
inline std::vector<int32_t> gen_row(std::mt19937_64& rng, int len, Dist d, const RmsCfg& c) {
  return quantize_row(gen_row_real(rng, len, d), c);
}

inline std::vector<int32_t> gen_gamma(std::mt19937_64& rng, int len, const RmsCfg& c) {
  std::normal_distribution<double> nrm(1.0, 0.25);
  std::vector<int32_t> g(len);
  for (int i = 0; i < len; ++i) g[i] = quantize(nrm(rng), c.gamma_frac, c.gamma_width);
  return g;
}

inline std::vector<int32_t> unit_gamma(int len, const RmsCfg& c) {
  return std::vector<int32_t>(len, quantize(1.0, c.gamma_frac, c.gamma_width));
}

}  // namespace rmsnorm
