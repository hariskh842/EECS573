// -----------------------------------------------------------------------------
// model_sweep.cpp
//
// Standalone (no RTL) accuracy evaluation of the fixed-point RMSNorm model
// against the double-precision reference. Fast way to explore an ablation
// configuration before spending simulation / synthesis time on it.
//
//   ./model_sweep [--seed=N] [--rows=N] [--csv=path]
// -----------------------------------------------------------------------------
#include <cstdio>
#include <cstring>
#include <string>

#include "rmsnorm_model.h"
#include "rmsnorm_stimulus.h"

using namespace rmsnorm;

int main(int argc, char** argv) {
  uint64_t seed = 1;
  int rows = 200;
  std::string csv;
  for (int i = 1; i < argc; ++i) {
    if (!strncmp(argv[i], "--seed=", 7)) seed = strtoull(argv[i] + 7, nullptr, 0);
    else if (!strncmp(argv[i], "--rows=", 7)) rows = atoi(argv[i] + 7);
    else if (!strncmp(argv[i], "--csv=", 6)) csv = argv[i] + 6;
  }

  RmsCfg c;
  std::mt19937_64 rng(seed);
  const double eps_real = 1e-5;
  const uint32_t eps = eps_q(eps_real, c);
  const int lens[] = {64, 256, 1024};
  const Dist dists[] = {Dist::Uniform, Dist::Gauss, Dist::Outlier, Dist::Tiny};

  FILE* f = csv.empty() ? nullptr : fopen(csv.c_str(), "w");
  if (f) fprintf(f, "dist,len,n,n_sat_ref,max_abs_lsb,rmse_lsb,bias_lsb,snr_db\n");

  printf("config: DW=%d GF=%d OF=%d MS_FRAC=%d MANT_FRAC=%d LUT=%d NR=%d\n",
         c.data_width, c.gamma_frac, c.out_frac, c.ms_frac, c.mant_frac, c.lut_addr_width, c.nr_iters);
  printf("%-8s %5s %8s %6s %10s %10s %10s %8s\n", "dist", "len", "n", "sat", "max|e|", "rmse", "bias", "SNR dB");

  ErrStats total;
  for (Dist d : dists) {
    for (int len : lens) {
      if (len > c.max_len) continue;
      ErrStats st;
      const auto gamma = gen_gamma(rng, len, c);
      for (int r = 0; r < rows; ++r) {
        const auto x  = gen_row(rng, len, d, c);
        const auto yq = rmsnorm_fixed(x, gamma, inv_len_q(len), eps, c);
        const auto yr = rmsnorm_ref(x, gamma, eps_real, c);
        for (int i = 0; i < len; ++i) st.add(yq[i], yr[i], c);
      }
      total.merge(st);
      printf("%-8s %5d %8llu %6llu %10.3f %10.4f %10.4f %8.2f\n", dist_name(d), len,
             (unsigned long long)st.n, (unsigned long long)st.n_sat_ref, st.max_abs, st.rmse(), st.bias(), st.snr_db());
      if (f) fprintf(f, "%s,%d,%llu,%llu,%.6f,%.6f,%.6f,%.4f\n", dist_name(d), len,
                     (unsigned long long)st.n, (unsigned long long)st.n_sat_ref, st.max_abs, st.rmse(), st.bias(), st.snr_db());
    }
  }
  printf("TOTAL    max|e|=%.3f LSB  rmse=%.4f LSB  SNR=%.2f dB\n", total.max_abs, total.rmse(), total.snr_db());
  if (f) fclose(f);
  return 0;
}
