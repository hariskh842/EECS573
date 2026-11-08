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

// Real-valued activations are quantised with in_frac fraction bits.
inline std::vector<int32_t> gen_row(std::mt19937_64& rng, int len, Dist d, const RmsCfg& c) {
  std::normal_distribution<double> nrm(0.0, 1.0);
  std::uniform_real_distribution<double> uni(-1.0, 1.0);
  std::vector<int32_t> x(len);
  // Fixed outlier channels (as in real LLMs, outliers sit in specific dims)
  for (int i = 0; i < len; ++i) {
    double v = 0.0;
    switch (d) {
      case Dist::Uniform: v = 4.0 * uni(rng); break;
      case Dist::Gauss:   v = 1.5 * nrm(rng); break;
      case Dist::Outlier: v = nrm(rng) * ((i % 97 == 13) ? 60.0 : 0.8); break;
      case Dist::Tiny:    v = 0.02 * nrm(rng); break;
    }
    x[i] = quantize(v, c.in_frac, c.data_width);
  }
  return x;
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
