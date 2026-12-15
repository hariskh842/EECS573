// -----------------------------------------------------------------------------
// model_dump.cpp
//
// Writes random test rows and the C++ model's bit-exact outputs so other
// implementations (scripts/llm/rmsnorm_fixed.py) can be checked against it.
//
//   ./model_dump --out=path [--rows=N] [--seed=N]
//
// Format, one row per line:
//   stride_log2 stat_len inv_len eps | x0 .. xN-1 | g0 .. gN-1 | y0 .. yN-1 | mant shift
// -----------------------------------------------------------------------------
#include <cstdio>
#include <cstring>
#include <string>

#include "rmsnorm_model.h"
#include "rmsnorm_stimulus.h"

using namespace rmsnorm;

int main(int argc, char** argv) {
  uint64_t seed = 7;
  int rows = 300;
  std::string out = "model_dump.txt";
  for (int i = 1; i < argc; ++i) {
    if (!strncmp(argv[i], "--seed=", 7)) seed = strtoull(argv[i] + 7, nullptr, 0);
    else if (!strncmp(argv[i], "--rows=", 7)) rows = atoi(argv[i] + 7);
    else if (!strncmp(argv[i], "--out=", 6)) out = argv[i] + 6;
  }
  RmsCfg c;
  std::mt19937_64 rng(seed);
  std::uniform_int_distribution<int> len_d(1, std::min(c.max_len, 256));
  std::uniform_int_distribution<int> dist_d(0, 3), stride_d(0, 3), eps_d(0, 2);
  FILE* f = fopen(out.c_str(), "w");
  if (!f) return 1;
  for (int r = 0; r < rows; ++r) {
    const int len = len_d(rng);
    const Dist d = static_cast<Dist>(dist_d(rng));
    auto x = gen_row(rng, len, d, c);
    if (r % 17 == 0) x.assign(len, 0);                      // zero rows
    const auto g = gen_gamma(rng, len, c);
    StatCfg sc;
    sc.stride_log2 = (r % 5 == 0) ? stride_d(rng) : 0;
    sc.stat_len = (r % 7 == 0) ? std::max(1, len / 2) : 0;
    const uint32_t inv_len = inv_len_q(static_cast<uint32_t>(sc.count(len)));
    const double eps_real[] = {0.0, 1e-5, 1e-2};
    const uint32_t eps = eps_q(eps_real[eps_d(rng)], c);
    RowTrace tr;
    const auto y = rmsnorm_fixed(x, g, inv_len, eps, c, &tr, sc);
    fprintf(f, "%d %d %u %u |", sc.stride_log2, sc.stat_len, inv_len, eps);
    for (int v : x) fprintf(f, " %d", v);
    fprintf(f, " |");
    for (int v : g) fprintf(f, " %d", v);
    fprintf(f, " |");
    for (int v : y) fprintf(f, " %d", v);
    fprintf(f, " | %u %d\n", tr.rs.mant, tr.shift);
  }
  fclose(f);
  printf("wrote %d rows to %s\n", rows, out.c_str());
  return 0;
}
