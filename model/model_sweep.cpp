// -----------------------------------------------------------------------------
// model_sweep.cpp
//
// Standalone (no RTL) accuracy evaluation of the bit-exact fixed-point model
// against the double-precision reference, for the configuration it was
// compiled with (-DCFG_xxx from the Makefile).
//
//   ./model_sweep [--seed=N] [--rows=N] [--csv=path] [--rsqrt-csv=path]
//
//   --csv        accuracy per (distribution, length, statistics config)
//   --rsqrt-csv  relative error of the 1/sqrt(m) engine over m in [1, 4)
// -----------------------------------------------------------------------------
#include <cstdio>
#include <cstring>
#include <string>

#include "rmsnorm_model.h"
#include "rmsnorm_stimulus.h"

using namespace rmsnorm;

static void rsqrt_curve(const RmsCfg& c, const std::string& path) {
  FILE* f = fopen(path.c_str(), "w");
  if (!f) return;
  fprintf(f, "m,rel_err\n");
  const uint64_t lo = uint64_t{1} << c.mant_frac, hi = uint64_t{4} << c.mant_frac;
  const uint64_t step = std::max<uint64_t>(1, (hi - lo) / 4096);
  double worst = 0, sum2 = 0;
  uint64_t n = 0;
  for (uint64_t m = lo; m < hi; ++m) {
    const double mm = double(m) / double(lo);
    const double ex = 1.0 / std::sqrt(mm);
    const double e = (double(rsqrt_mant(m, c)) / std::ldexp(1.0, c.y_frac) - ex) / ex;
    worst = std::max(worst, std::fabs(e));
    sum2 += e * e;
    ++n;
    if ((m - lo) % step == 0) fprintf(f, "%.6f,%.9e\n", mm, e);
  }
  fclose(f);
  printf("rsqrt engine %s: max |rel err| %.3e (%.1f bits), rms %.3e\n", rsqrt_impl_name(c.rsqrt_impl), worst,
         -std::log2(worst), std::sqrt(sum2 / n));
}

int main(int argc, char** argv) {
  uint64_t seed = 1;
  int rows = 200;
  std::string csv, rsqrt_csv;
  for (int i = 1; i < argc; ++i) {
    if (!strncmp(argv[i], "--seed=", 7)) seed = strtoull(argv[i] + 7, nullptr, 0);
    else if (!strncmp(argv[i], "--rows=", 7)) rows = atoi(argv[i] + 7);
    else if (!strncmp(argv[i], "--csv=", 6)) csv = argv[i] + 6;
    else if (!strncmp(argv[i], "--rsqrt-csv=", 12)) rsqrt_csv = argv[i] + 12;
  }

  RmsCfg c;
  std::mt19937_64 rng(seed);
  const double eps_real = 1e-5;
  const uint32_t eps = eps_q(eps_real, c);
  const int lens[] = {64, 256, 1024};
  const Dist dists[] = {Dist::Uniform, Dist::Gauss, Dist::Outlier, Dist::Tiny};
  // Statistics configurations: {stride_log2, stat_len divisor (0 = whole row)}
  const int stat_cfgs[][2] = {{0, 0}, {1, 0}, {2, 0}, {3, 0}, {4, 0}, {0, 2}, {0, 4}, {0, 8}, {0, 16}};

  if (!rsqrt_csv.empty()) rsqrt_curve(c, rsqrt_csv);

  FILE* f = csv.empty() ? nullptr : fopen(csv.c_str(), "w");
  if (f)
    fprintf(f, "dist,len,stat_stride_log2,stat_frac,n,n_sat_ref,max_abs_lsb,rmse_lsb,bias_lsb,snr_db,"
               "e2e_max_abs_lsb,e2e_rmse_lsb,e2e_snr_db\n");

  printf("config: DW=%d GF=%d OF=%d MS_FRAC=%d MANT_FRAC=%d YF=%d RSQRT=%s LUT=%d NR=%d PWL=%d GAMMA=%d SQ_DROP=%d\n",
         c.data_width, c.gamma_frac, c.out_frac, c.ms_frac, c.mant_frac, c.y_frac, rsqrt_impl_name(c.rsqrt_impl),
         c.lut_addr_width, c.nr_iters, c.pwl_addr_width, c.gamma_en, c.sq_drop);
  printf("%-8s %5s %6s %5s %8s %6s %10s %10s %10s %8s\n", "dist", "len", "stride", "frac", "n", "sat", "max|e|",
         "rmse", "bias", "SNR dB");

  ErrStats total, total_e2e;
  for (Dist d : dists) {
    for (int len : lens) {
      if (len > c.max_len) continue;
      // Same rows/gamma for every statistics configuration (paired comparison)
      std::vector<std::vector<double>> xrs;
      std::vector<std::vector<int32_t>> xs;
      for (int r = 0; r < rows; ++r) {
        xrs.push_back(gen_row_real(rng, len, d));
        xs.push_back(quantize_row(xrs.back(), c));
      }
      const auto gamma = c.gamma_en ? gen_gamma(rng, len, c) : unit_gamma(len, c);
      for (const auto& sc_cfg : stat_cfgs) {
        StatCfg sc;
        sc.stride_log2 = sc_cfg[0];
        sc.stat_len = sc_cfg[1] ? len / sc_cfg[1] : 0;
        if (sc.count(len) < 1) continue;
        const uint32_t inv_len = inv_len_q(static_cast<uint32_t>(sc.count(len)));
        ErrStats st, e2e;
        for (size_t r = 0; r < xs.size(); ++r) {
          // (1) datapath error: fixed IN_FRAC input, reference from the same integers
          const auto yq = rmsnorm_fixed(xs[r], gamma, inv_len, eps, c, nullptr, sc);
          const auto yr = rmsnorm_ref(xs[r], gamma, eps_real, c);
          for (int i = 0; i < len; ++i) st.add(yq[i], yr[i], c);
          // (2) end-to-end: host scales each row by 2^s, reference from real values
          const int sh = std::min(row_scale_shift(xrs[r], c.data_width), max_shift_for_eps(eps_real, c));
          const auto xe = quantize_row_shift(xrs[r], sh, c);
          const auto ye_hw = rmsnorm_fixed(xe, gamma, inv_len, eps_q_shift(eps_real, sh, c), c, nullptr, sc);
          const auto ye = rmsnorm_ref_real(xrs[r], gamma, eps_real, c);
          for (int i = 0; i < len; ++i) e2e.add(ye_hw[i], ye[i], c);
        }
        const double frac = sc_cfg[1] ? 1.0 / sc_cfg[1] : 1.0;
        if (sc.stride_log2 == 0 && sc.stat_len == 0) {
          total.merge(st);
          total_e2e.merge(e2e);
        }
        printf("%-8s %5d %6d %5.3f %8llu %6llu %10.3f %10.4f %10.4f %8.2f\n", dist_name(d), len, 1 << sc.stride_log2,
               frac, (unsigned long long)st.n, (unsigned long long)st.n_sat_ref, st.max_abs, st.rmse(), st.bias(),
               st.snr_db());
        if (f)
          fprintf(f, "%s,%d,%d,%.4f,%llu,%llu,%.6f,%.6f,%.6f,%.4f,%.6f,%.6f,%.4f\n", dist_name(d), len,
                  sc.stride_log2, frac, (unsigned long long)st.n, (unsigned long long)st.n_sat_ref, st.max_abs,
                  st.rmse(), st.bias(), st.snr_db(), e2e.max_abs, e2e.rmse(), e2e.snr_db());
      }
    }
  }
  printf("TOTAL (full statistics)  max|e|=%.3f LSB  rmse=%.4f LSB  SNR=%.2f dB   end-to-end SNR=%.2f dB\n",
         total.max_abs, total.rmse(), total.snr_db(), total_e2e.snr_db());
  if (f) fclose(f);
  return 0;
}
