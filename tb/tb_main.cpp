// -----------------------------------------------------------------------------
// tb_main.cpp
//
// Verilator testbench for rmsnorm_top (all design-space variants).
//
//   * Host CPU (RmsnormHost over ApbMaster) configures and launches jobs.
//   * AxisSource streams input rows, AxisSink collects outputs, both with
//     optional random throttling; LANES elements per beat.
//   * Every output element is compared bit-exactly against the C++ model, and
//     accuracy vs. a double-precision reference is reported for the ablation.
//   * A throughput benchmark measures steady-state cycles per row.
//
// Usage:  Vrmsnorm_top [--seed=N] [--random=N] [--quick] [--csv=path] [--bench-only]
//                      [--color] [--trace --vcd=path] [+verilator+...]
// Exit status is non-zero if any check fails.
// -----------------------------------------------------------------------------
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#include "apb_master.h"
#include "axis.h"
#include "rmsnorm_host.h"
#include "rmsnorm_model.h"
#include "rmsnorm_stimulus.h"
#include "sim.h"

using namespace rmsnorm;

// -----------------------------------------------------------------------------
// Terminal colors (enabled with --color; the Makefile passes it on a TTY)
// -----------------------------------------------------------------------------
static bool g_color = false;
static const char* col(const char* code) { return g_color ? code : ""; }
#define C_RST  col("\033[0m")
#define C_HEAD col("\033[1;36m")
#define C_OK   col("\033[1;32m")
#define C_BAD  col("\033[1;31m")
#define C_DIM  col("\033[2m")

// -----------------------------------------------------------------------------
// Options
// -----------------------------------------------------------------------------
struct Options {
  uint64_t seed = 1;
  int num_random = 12;
  bool quick = false;
  bool bench_only = false;
  bool trace = false;
  bool color = false;
  std::string csv = "results.csv";
  std::string vcd = "wave.vcd";
};

static Options parse_args(int argc, char** argv) {
  Options o;
  for (int i = 1; i < argc; ++i) {
    const char* a = argv[i];
    if (!strncmp(a, "--seed=", 7)) o.seed = strtoull(a + 7, nullptr, 0);
    else if (!strncmp(a, "--random=", 9)) o.num_random = atoi(a + 9);
    else if (!strcmp(a, "--quick")) o.quick = true;
    else if (!strcmp(a, "--bench-only")) o.bench_only = true;
    else if (!strcmp(a, "--trace")) o.trace = true;
    else if (!strcmp(a, "--color")) o.color = true;
    else if (!strncmp(a, "--csv=", 6)) o.csv = a + 6;
    else if (!strncmp(a, "--vcd=", 6)) o.vcd = a + 6;
  }
  return o;
}

// -----------------------------------------------------------------------------
// Test bookkeeping
// -----------------------------------------------------------------------------
struct Checker {
  int checks = 0, failures = 0;
  bool expect(bool cond, const std::string& what) {
    ++checks;
    if (!cond) {
      ++failures;
      fprintf(stderr, "  %s[FAIL]%s %s\n", C_BAD, C_RST, what.c_str());
    }
    return cond;
  }
};

struct JobCase {
  std::string name;
  std::vector<std::vector<int32_t>> rows;
  std::vector<int32_t> gamma;
  double eps_real = 1e-5;
  double src_valid_prob = 1.0;
  double sink_ready_prob = 1.0;
  bool use_irq = false;
  int bad_last_row = -1;  // inject a TLAST error in this row ...
  int bad_last_at = -1;   // ... at this element index
  StatCfg stat{};         // statistics subsampling / partial length
};

struct Env {
  RmsCfg cfg;
  Sim& sim;
  ApbMaster& apb;
  AxisSource& src;
  AxisSink& sink;
  RmsnormHost& host;
  Checker& chk;
  FILE* csv;
};

// Gamma the model and reference should use: the real vector, or 1.0 when the
// design has gamma folded away (GAMMA_EN=0).
static std::vector<int32_t> effective_gamma(const Env& e, const std::vector<int32_t>& g) {
  return e.cfg.gamma_en ? g : unit_gamma(static_cast<int>(g.size()), e.cfg);
}

// Round a length down to a multiple of the lane count (at least one beat).
static int lane_len(const RmsCfg& c, int n) { return std::max(c.lanes, (n / c.lanes) * c.lanes); }

// -----------------------------------------------------------------------------
// Run one accelerator job and check it
// -----------------------------------------------------------------------------
struct JobResult {
  bool pass = false;
  uint32_t hw_cycles = 0;
  ErrStats st;
};

static JobResult run_job(Env& e, const JobCase& jc, bool quiet = false) {
  const int len = static_cast<int>(jc.rows.at(0).size());
  const int nrows = static_cast<int>(jc.rows.size());
  const int fails_before = e.chk.failures;
  const uint32_t eps_reg = eps_q(jc.eps_real, e.cfg);
  const std::vector<int32_t> gamma = effective_gamma(e, jc.gamma);

  e.src.set_valid_prob(jc.src_valid_prob);
  e.sink.set_ready_prob(jc.sink_ready_prob);
  e.sink.clear();

  e.host.load_gamma(jc.gamma);
  const uint32_t inv_len = e.host.configure(len, eps_reg, nrows, jc.stat);
  for (int r = 0; r < nrows; ++r) e.src.push_row(jc.rows[r], (r == jc.bad_last_row) ? jc.bad_last_at : -1);

  const uint64_t t0 = e.sim.cycle();
  e.chk.expect(!e.host.start(jc.use_irq), jc.name + ": START accepted");
  const uint64_t timeout = 2000 + uint64_t(nrows) * len * 40 / (jc.src_valid_prob * jc.sink_ready_prob);
  const bool done = e.host.wait_done(jc.use_irq, timeout);
  const uint64_t wall = e.sim.cycle() - t0;
  e.chk.expect(done, jc.name + ": job completes");

  const uint32_t status = e.host.status();
  JobResult res;
  res.hw_cycles = e.host.cycles();
  const uint32_t dbg = e.host.dbg_rsqrt();
  const bool expect_err = jc.bad_last_row >= 0;
  e.chk.expect(!(status & reg::kStatusBusy), jc.name + ": not busy after done");
  e.chk.expect(((status & reg::kStatusErr) != 0) == expect_err, jc.name + ": STATUS.ERR as expected");
  e.host.clear_status();
  e.chk.expect((e.host.status() & (reg::kStatusDone | reg::kStatusErr)) == 0, jc.name + ": W1C clears status");
  if (jc.use_irq) e.chk.expect(e.sim.dut()->irq_o == 0, jc.name + ": irq deasserts after W1C");
  e.chk.expect(e.src.empty(), jc.name + ": all input consumed");

  // ---- compare data ----
  const auto& beats = e.sink.beats();
  const std::vector<int32_t> got = e.sink.elements();
  const int beats_per_row = len / e.cfg.lanes;
  e.chk.expect(got.size() == size_t(nrows) * len,
               jc.name + ": output count " + std::to_string(got.size()) + " == " + std::to_string(nrows * len));

  uint64_t mismatches = 0, last_errs = 0;
  RowTrace tr;
  for (int r = 0; r < nrows; ++r) {
    const auto yq = rmsnorm_fixed(jc.rows[r], gamma, inv_len, eps_reg, e.cfg, &tr, jc.stat);
    const auto yr = rmsnorm_ref(jc.rows[r], gamma, jc.eps_real, e.cfg);
    for (int i = 0; i < len; ++i) {
      const size_t k = size_t(r) * len + i;
      if (k >= got.size()) break;
      if (got[k] != yq[i]) {
        if (mismatches < 8)
          fprintf(stderr, "  %s[MISMATCH]%s %s row %d elem %d: x=%d g=%d hw=%d model=%d\n", C_BAD, C_RST,
                  jc.name.c_str(), r, i, jc.rows[r][i], gamma[i], got[k], yq[i]);
        ++mismatches;
      }
      res.st.add(got[k], yr[i], e.cfg);
    }
    for (int b = 0; b < beats_per_row; ++b) {
      const size_t k = size_t(r) * beats_per_row + b;
      if (k < beats.size() && beats[k].last != (b == beats_per_row - 1)) ++last_errs;
    }
  }
  e.chk.expect(mismatches == 0, jc.name + ": bit-exact vs model (" + std::to_string(mismatches) + " mismatches)");
  e.chk.expect(last_errs == 0, jc.name + ": output TLAST placement");
  // Internal state of the last row (rows are processed in order)
  const uint32_t exp_dbg = (uint32_t(tr.shift & 0xFF) << 16) | (tr.rs.mant & 0xFFFF);
  e.chk.expect(dbg == exp_dbg, jc.name + ": DBG_RSQRT matches model");

  res.pass = (e.chk.failures == fails_before);
  const ErrStats& st = res.st;
  if (!quiet || !res.pass)
    printf("  %-28s N=%-5d rows=%-3d cyc=%-7u cyc/row=%-7.1f max|e|=%-7.3f rmse=%-7.4f SNR=%6.2fdB  %s\n",
           jc.name.c_str(), len, nrows, res.hw_cycles, double(res.hw_cycles) / nrows, st.max_abs, st.rmse(),
           st.snr_db(), res.pass ? (std::string(C_OK) + "PASS" + C_RST).c_str()
                                 : (std::string(C_BAD) + "FAIL" + C_RST).c_str());
  if (e.csv)
    fprintf(e.csv, "%s,%d,%d,%u,%" PRIu64 ",%.6f,%.6f,%.6f,%.4f,%" PRIu64 ",%" PRIu64 ",%d,%d,%d,\n",
            jc.name.c_str(), len, nrows, res.hw_cycles, wall, st.max_abs, st.rmse(), st.bias(), st.snr_db(),
            st.n_sat_ref, mismatches, res.pass, jc.stat.stride_log2, jc.stat.stat_len);
  return res;
}

// -----------------------------------------------------------------------------
// Register-interface tests
// -----------------------------------------------------------------------------
static void test_csr(Env& e) {
  printf("%s[csr]%s\n", C_HEAD, C_RST);
  bool err = false;
  const std::string probe = e.host.probe();
  e.chk.expect(probe.empty(), "probe: " + (probe.empty() ? e.host.hw_desc() : probe));
  printf("  %s\n", e.host.hw_desc().c_str());

  // Read-back of RW registers
  const struct { uint32_t addr, val; } rw[] = {{reg::kVecLen, 37},      {reg::kInvLen, 0x12345678},
                                               {reg::kEps, 0xCAFEF00D}, {reg::kNumRows, 9},
                                               {reg::kGammaIdx, 5},     {reg::kStatCfg, 3},
                                               {reg::kStatLen, 17}};
  for (auto& r : rw) {
    e.chk.expect(!e.apb.write(r.addr, r.val), "RW write ok");
    e.chk.expect(e.apb.read(r.addr) == r.val, "RW readback @0x" + std::to_string(r.addr));
  }
  e.apb.write(reg::kStatCfg, 0);
  e.apb.write(reg::kStatLen, 0);

  // Error responses
  e.apb.read(0x80, &err);
  e.chk.expect(err, "unmapped read -> PSLVERR");
  e.apb.read(0x02, &err);
  e.chk.expect(err, "misaligned read -> PSLVERR");
  e.chk.expect(e.apb.write(reg::kId, 0), "write to RO -> PSLVERR");

  e.apb.write(reg::kNumRows, 1);
  e.apb.write(reg::kVecLen, 0);
  e.chk.expect(e.host.start(false), "START with VEC_LEN=0 -> PSLVERR");
  e.apb.write(reg::kVecLen, e.cfg.max_len + e.cfg.lanes);
  e.chk.expect(e.host.start(false), "START with VEC_LEN>MaxLen -> PSLVERR");
  if (e.cfg.lanes > 1) {
    e.apb.write(reg::kVecLen, e.cfg.lanes + 1);
    e.chk.expect(e.host.start(false), "START with VEC_LEN not a multiple of LANES -> PSLVERR");
  }
  e.chk.expect(!(e.host.status() & reg::kStatusBusy), "rejected START does not set BUSY");

  if (e.cfg.gamma_en) {
    e.apb.write(reg::kGammaIdx, e.cfg.max_len);
    e.chk.expect(e.apb.write(reg::kGammaData, 0), "GAMMA_DATA past MaxLen -> PSLVERR");
  } else {
    e.apb.write(reg::kGammaIdx, 0);
    e.chk.expect(e.apb.write(reg::kGammaData, 0), "GAMMA_DATA with gamma folded away -> PSLVERR");
  }

  // Busy protection: start with no input available -> core waits for input
  const int len = lane_len(e.cfg, 16);
  std::mt19937_64 rng(7);
  const auto gamma = unit_gamma(len, e.cfg);
  const auto row = gen_row(rng, len, Dist::Gauss, e.cfg);
  e.host.load_gamma(gamma);
  const uint32_t inv_len = e.host.configure(len, eps_q(1e-5, e.cfg), 1);
  e.sink.clear();
  e.chk.expect(!e.host.start(false), "START ok");
  e.chk.expect((e.host.status() & reg::kStatusBusy) != 0, "BUSY while waiting for input");
  e.chk.expect(e.apb.write(reg::kVecLen, 8), "VEC_LEN write while busy -> PSLVERR");
  e.chk.expect(e.apb.write(reg::kStatCfg, 1), "STAT_CFG write while busy -> PSLVERR");
  e.chk.expect(e.apb.write(reg::kGammaData, 0), "GAMMA_DATA write while busy -> PSLVERR");
  e.chk.expect(e.host.start(false), "START while busy -> PSLVERR");
  e.chk.expect(e.apb.read(reg::kVecLen) == uint32_t(len), "VEC_LEN unchanged");
  e.src.push_row(row);
  e.chk.expect(e.host.wait_done(false, 5000), "job completes after input arrives");
  e.host.clear_status();
  const auto yq = rmsnorm_fixed(row, gamma, inv_len, eps_q(1e-5, e.cfg), e.cfg);
  e.chk.expect(e.sink.elements() == yq, "busy-protection job output bit-exact");
}

// -----------------------------------------------------------------------------
// Throughput benchmark: back-to-back rows at full rate, no back-pressure.
// Steady-state cycles/row = (cycles(R2 rows) - cycles(R1 rows)) / (R2 - R1),
// which removes the pipeline fill/drain that a single job includes.
// -----------------------------------------------------------------------------
struct BenchPoint {
  int len;
  double steady_cpr;   // steady-state cycles per row
  uint32_t latency;    // cycles for a single row (START -> DONE)
};

static std::vector<BenchPoint> bench(Env& e, std::mt19937_64& rng) {
  printf("%s[bench]%s\n", C_HEAD, C_RST);
  std::vector<BenchPoint> pts;
  const int lens[] = {std::min(64, e.cfg.max_len), std::min(256, e.cfg.max_len), e.cfg.max_len};
  for (int len : lens) {
    len = lane_len(e.cfg, len);
    const auto gamma = gen_gamma(rng, len, e.cfg);
    uint32_t cyc[3] = {0, 0, 0};
    const int rows[3] = {1, 4, 12};
    bool pass = true;
    for (int k = 0; k < 3; ++k) {
      JobCase jc{"bench_n" + std::to_string(len) + "_r" + std::to_string(rows[k]), {}, gamma};
      for (int r = 0; r < rows[k]; ++r) jc.rows.push_back(gen_row(rng, len, Dist::Gauss, e.cfg));
      const JobResult res = run_job(e, jc, /*quiet=*/true);
      cyc[k] = res.hw_cycles;
      pass = pass && res.pass;
    }
    const double steady = double(cyc[2] - cyc[1]) / (rows[2] - rows[1]);
    pts.push_back({len, steady, cyc[0]});
    printf("  bench N=%-5d latency(1 row)=%-7u steady-state cycles/row=%-8.1f elements/cycle=%.3f  %s\n", len, cyc[0],
           steady, len / steady,
           pass ? (std::string(C_OK) + "PASS" + C_RST).c_str() : (std::string(C_BAD) + "FAIL" + C_RST).c_str());
    if (e.csv)
      fprintf(e.csv, "bench_summary_n%d,%d,0,%u,0,0,0,0,0,0,0,%d,0,0,%.3f\n", len, len, cyc[0], pass, steady);
  }
  return pts;
}

// -----------------------------------------------------------------------------
// main
// -----------------------------------------------------------------------------
int main(int argc, char** argv) {
  const Options opt = parse_args(argc, argv);
  g_color = opt.color;
  RmsCfg cfg;
  std::mt19937_64 rng(opt.seed);

  Sim sim(argc, argv, opt.trace, opt.vcd);
  ApbMaster apb(sim);
  AxisSource src(sim, rng, cfg.lanes, cfg.data_width);
  AxisSink sink(sim, rng, cfg.lanes, cfg.out_width);
  sim.add(&apb);
  sim.add(&src);
  sim.add(&sink);
  sim.reset();

  RmsnormHost host(sim, apb, cfg);
  Checker chk;
  FILE* csv = fopen(opt.csv.c_str(), "w");
  if (csv)
    fprintf(csv, "test,len,rows,hw_cycles,wall_cycles,max_abs_lsb,rmse_lsb,bias_lsb,snr_db,n_sat_ref,mismatches,"
                 "pass,stat_stride_log2,stat_len,steady_cycles_per_row\n");
  Env env{cfg, sim, apb, src, sink, host, chk, csv};

  printf("rmsnorm tb  seed=%" PRIu64 "  rsqrt=%s lanes=%d bufs=%d gamma=%d sq_drop=%d\n", opt.seed,
         rsqrt_impl_name(cfg.rsqrt_impl), cfg.lanes, cfg.num_bufs, cfg.gamma_en, cfg.sq_drop);
  try {
    if (opt.bench_only) {
      const std::string probe = host.probe();
      chk.expect(probe.empty(), "probe: " + probe);
      bench(env, rng);
    } else {
      test_csr(env);

      // ---------------- directed ----------------
      printf("%s[directed]%s\n", C_HEAD, C_RST);
      const int L = cfg.lanes;
      const int n_small = lane_len(cfg, std::min(64, cfg.max_len));
      const int n_mid = lane_len(cfg, std::min(256, cfg.max_len));
      auto row_of = [](int n, int32_t v) { return std::vector<int32_t>(n, v); };
      const int32_t xmax = (1 << (cfg.data_width - 1)) - 1;
      const int32_t xmin = -(1 << (cfg.data_width - 1));
      // Directed magnitudes, limited to what DATA_WIDTH can represent
      auto fit = [&](int32_t v) { return std::max(xmin, std::min(xmax, v)); };

      std::vector<JobCase> directed;
      directed.push_back({"const_pos", {row_of(n_small, fit(100))}, unit_gamma(n_small, cfg)});
      directed.push_back({"const_neg_full_scale", {row_of(n_small, xmin)}, unit_gamma(n_small, cfg)});
      directed.push_back({"const_pos_full_scale", {row_of(n_small, xmax)}, gen_gamma(rng, n_small, cfg)});
      directed.push_back({"zeros_eps", {row_of(n_small, 0)}, unit_gamma(n_small, cfg)});
      {
        JobCase jc{"zeros_eps0", {row_of(n_small, 0)}, unit_gamma(n_small, cfg)};
        jc.eps_real = 0.0;  // exercises the rsqrt zero-operand path
        directed.push_back(jc);
      }
      {
        auto r = row_of(n_mid, 0);
        r[n_mid / 3] = fit(1000);
        directed.push_back({"single_spike", {r}, unit_gamma(n_mid, cfg)});
      }
      {
        std::vector<int32_t> r(n_small);
        for (int i = 0; i < n_small; ++i) r[i] = (i & 1) ? -fit(300) : fit(300);
        directed.push_back({"alternating", {r}, gen_gamma(rng, n_small, cfg)});
      }
      {
        std::vector<int32_t> r(L);
        for (int i = 0; i < L; ++i) r[i] = 5 - 3 * i;
        directed.push_back({"one_beat", {r}, gen_gamma(rng, L, cfg)});
      }
      {
        std::vector<int32_t> r(2 * L);
        for (int i = 0; i < 2 * L; ++i) r[i] = (i % 3) - 7;
        directed.push_back({"two_beats", {r}, gen_gamma(rng, 2 * L, cfg)});
      }
      directed.push_back({"len_max", {gen_row(rng, cfg.max_len, Dist::Gauss, cfg)}, gen_gamma(rng, cfg.max_len, cfg)});
      {
        JobCase jc{"multi_row_mixed", {}, gen_gamma(rng, n_mid, cfg)};
        jc.rows = {gen_row(rng, n_mid, Dist::Gauss, cfg), gen_row(rng, n_mid, Dist::Tiny, cfg),
                   gen_row(rng, n_mid, Dist::Outlier, cfg), gen_row(rng, n_mid, Dist::Uniform, cfg)};
        directed.push_back(jc);
      }
      {
        JobCase jc{"backpressure_irq", {}, gen_gamma(rng, n_mid, cfg)};
        jc.rows = {gen_row(rng, n_mid, Dist::Gauss, cfg), gen_row(rng, n_mid, Dist::Gauss, cfg),
                   gen_row(rng, n_mid, Dist::Gauss, cfg)};
        jc.src_valid_prob = 0.5;
        jc.sink_ready_prob = 0.3;
        jc.use_irq = true;
        directed.push_back(jc);
      }
      {
        JobCase jc{"slow_source_fast_sink", {}, gen_gamma(rng, n_mid, cfg)};
        jc.rows = {gen_row(rng, n_mid, Dist::Gauss, cfg), gen_row(rng, n_mid, Dist::Gauss, cfg),
                   gen_row(rng, n_mid, Dist::Gauss, cfg)};
        jc.src_valid_prob = 0.3;
        directed.push_back(jc);
      }
      {
        JobCase jc{"tlast_error", {}, unit_gamma(n_small, cfg)};
        jc.rows = {gen_row(rng, n_small, Dist::Gauss, cfg), gen_row(rng, n_small, Dist::Gauss, cfg)};
        jc.bad_last_row = 1;
        jc.bad_last_at = n_small / 2;
        directed.push_back(jc);
      }
      for (auto& jc : directed) run_job(env, jc);

      // ---------------- statistics variants (runtime STAT_CFG / STAT_LEN) ----
      printf("%s[statistics]%s\n", C_HEAD, C_RST);
      const int n_stat = lane_len(cfg, std::min(512, cfg.max_len));
      const auto g_stat = gen_gamma(rng, n_stat, cfg);
      std::vector<std::vector<int32_t>> stat_rows;
      for (int r = 0; r < 3; ++r) stat_rows.push_back(gen_row(rng, n_stat, r == 2 ? Dist::Outlier : Dist::Gauss, cfg));
      const struct { const char* name; int stride; int len_div; } stat_cases[] = {
          {"stat_full", 0, 0},     {"stat_stride2", 1, 0},  {"stat_stride8", 3, 0},
          {"stat_partial_1_2", 0, 2}, {"stat_partial_1_8", 0, 8}, {"stat_stride2_partial_1_2", 1, 2}};
      for (const auto& sc : stat_cases) {
        JobCase jc{sc.name, stat_rows, g_stat};
        jc.stat.stride_log2 = sc.stride;
        jc.stat.stat_len = sc.len_div ? n_stat / sc.len_div : 0;
        run_job(env, jc);
      }

      // ---------------- random ----------------
      printf("%s[random]%s\n", C_HEAD, C_RST);
      const Dist dists[] = {Dist::Uniform, Dist::Gauss, Dist::Outlier, Dist::Tiny};
      std::uniform_int_distribution<int> len_dist(1, cfg.max_len / L);
      std::uniform_int_distribution<int> rows_dist(1, opt.quick ? 2 : 6);
      std::uniform_int_distribution<int> stride_dist(0, 3);
      std::uniform_real_distribution<double> prob(0.3, 1.0);
      const int num_random = opt.quick ? std::min(opt.num_random, 4) : opt.num_random;
      for (int t = 0; t < num_random; ++t) {
        const Dist d = dists[t % 4];
        const int len = len_dist(rng) * L;
        JobCase jc{std::string("rand_") + dist_name(d) + "_" + std::to_string(t), {}, gen_gamma(rng, len, cfg)};
        const int nrows = rows_dist(rng);
        for (int r = 0; r < nrows; ++r) jc.rows.push_back(gen_row(rng, len, d, cfg));
        jc.src_valid_prob = (t % 3 == 0) ? 1.0 : prob(rng);
        jc.sink_ready_prob = (t % 3 == 0) ? 1.0 : prob(rng);
        jc.use_irq = (t % 2) == 1;
        if (t % 4 == 3) jc.stat.stride_log2 = stride_dist(rng);
        run_job(env, jc);
      }

      bench(env, rng);
    }
  } catch (const std::exception& ex) {
    fprintf(stderr, "EXCEPTION: %s\n", ex.what());
    chk.expect(false, "no exceptions");
  }

  chk.expect(sink.protocol_errors() == 0, "AXIS output stable while stalled");
  if (csv) fclose(csv);

  printf("\n%d checks, %d failures, %" PRIu64 " cycles, %" PRIu64 " APB transfers\n", chk.checks, chk.failures,
         sim.cycle(), apb.num_transfers());
  printf("%s%s%s\n", chk.failures ? C_BAD : C_OK, chk.failures ? "*** TEST FAILED ***" : "*** TEST PASSED ***", C_RST);
  return chk.failures ? 1 : 0;
}
