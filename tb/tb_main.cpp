// -----------------------------------------------------------------------------
// tb_main.cpp
//
// Verilator testbench for rmsnorm_top.
//
//   * Host CPU (RmsnormHost over ApbMaster) configures and launches jobs.
//   * AxisSource streams input rows, AxisSink collects outputs, both with
//     optional random throttling.
//   * Every output element is compared bit-exactly against the C++ model, and
//     accuracy vs. a double-precision reference is reported for the ablation.
//
// Usage:  Vrmsnorm_top [--seed=N] [--random=N] [--quick] [--csv=path] [+verilator+...]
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

// -----------------------------------------------------------------------------
// Run one accelerator job and check it
// -----------------------------------------------------------------------------
static bool run_job(Env& e, const JobCase& jc) {
  const int len = static_cast<int>(jc.rows.at(0).size());
  const int nrows = static_cast<int>(jc.rows.size());
  const int fails_before = e.chk.failures;
  const uint32_t eps_reg = eps_q(jc.eps_real, e.cfg);
  const uint32_t inv_len = inv_len_q(len);

  e.src.set_valid_prob(jc.src_valid_prob);
  e.sink.set_ready_prob(jc.sink_ready_prob);
  e.sink.clear();

  e.host.load_gamma(jc.gamma);
  e.host.configure(len, eps_reg, nrows);
  for (int r = 0; r < nrows; ++r) e.src.push_row(jc.rows[r], (r == jc.bad_last_row) ? jc.bad_last_at : -1);

  const uint64_t t0 = e.sim.cycle();
  e.chk.expect(!e.host.start(jc.use_irq), jc.name + ": START accepted");
  const uint64_t timeout = 1000 + uint64_t(nrows) * len * 40 / (jc.src_valid_prob * jc.sink_ready_prob);
  const bool done = e.host.wait_done(jc.use_irq, timeout);
  const uint64_t wall = e.sim.cycle() - t0;
  e.chk.expect(done, jc.name + ": job completes");

  const uint32_t status = e.host.status();
  const uint32_t hw_cycles = e.host.cycles();
  const uint32_t dbg = e.host.dbg_rsqrt();
  const bool expect_err = jc.bad_last_row >= 0;
  e.chk.expect(!(status & reg::kStatusBusy), jc.name + ": not busy after done");
  e.chk.expect(((status & reg::kStatusErr) != 0) == expect_err, jc.name + ": STATUS.ERR as expected");
  e.host.clear_status();
  e.chk.expect((e.host.status() & (reg::kStatusDone | reg::kStatusErr)) == 0, jc.name + ": W1C clears status");
  if (jc.use_irq) e.chk.expect(e.sim.dut()->irq_o == 0, jc.name + ": irq deasserts after W1C");
  e.chk.expect(e.src.empty(), jc.name + ": all input consumed");

  // ---- compare data ----
  auto& beats = e.sink.beats();
  e.chk.expect(beats.size() == size_t(nrows) * len,
               jc.name + ": output count " + std::to_string(beats.size()) + " == " + std::to_string(nrows * len));

  ErrStats st;
  uint64_t mismatches = 0, last_errs = 0;
  RowTrace tr;
  for (int r = 0; r < nrows; ++r) {
    const auto yq = rmsnorm_fixed(jc.rows[r], jc.gamma, inv_len, eps_reg, e.cfg, &tr);
    const auto yr = rmsnorm_ref(jc.rows[r], jc.gamma, jc.eps_real, e.cfg);
    for (int i = 0; i < len; ++i) {
      const size_t k = size_t(r) * len + i;
      if (k >= beats.size()) break;
      if (beats[k].data != yq[i]) {
        if (mismatches < 8)
          fprintf(stderr, "  %s[MISMATCH]%s %s row %d elem %d: x=%d g=%d hw=%d model=%d\n", C_BAD, C_RST, jc.name.c_str(), r, i,
                  jc.rows[r][i], jc.gamma[i], beats[k].data, yq[i]);
        ++mismatches;
      }
      if (beats[k].last != (i == len - 1)) ++last_errs;
      st.add(beats[k].data, yr[i], e.cfg);
    }
  }
  e.chk.expect(mismatches == 0, jc.name + ": bit-exact vs model (" + std::to_string(mismatches) + " mismatches)");
  e.chk.expect(last_errs == 0, jc.name + ": output TLAST placement");
  // Internal state of the last row
  const uint32_t exp_dbg = (uint32_t(tr.shift & 0xFF) << 16) | (tr.rs.mant & 0xFFFF);
  e.chk.expect(dbg == exp_dbg, jc.name + ": DBG_RSQRT matches model");

  const bool pass = (e.chk.failures == fails_before);
  printf("  %-28s N=%-5d rows=%-3d cyc=%-7u cyc/row=%-7.1f max|e|=%-7.3f rmse=%-7.4f SNR=%6.2fdB  %s\n",
         jc.name.c_str(), len, nrows, hw_cycles, double(hw_cycles) / nrows, st.max_abs, st.rmse(), st.snr_db(),
         pass ? (std::string(C_OK) + "PASS" + C_RST).c_str() : (std::string(C_BAD) + "FAIL" + C_RST).c_str());
  if (e.csv)
    fprintf(e.csv, "%s,%d,%d,%u,%" PRIu64 ",%.6f,%.6f,%.6f,%.4f,%" PRIu64 ",%" PRIu64 ",%d\n", jc.name.c_str(), len,
            nrows, hw_cycles, wall, st.max_abs, st.rmse(), st.bias(), st.snr_db(), st.n_sat_ref, mismatches, pass);
  return pass;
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
  const struct { uint32_t addr, val; } rw[] = {
      {reg::kVecLen, 37}, {reg::kInvLen, 0x12345678}, {reg::kEps, 0xCAFEF00D}, {reg::kNumRows, 9}, {reg::kGammaIdx, 5}};
  for (auto& r : rw) {
    e.chk.expect(!e.apb.write(r.addr, r.val), "RW write ok");
    e.chk.expect(e.apb.read(r.addr) == r.val, "RW readback @0x" + std::to_string(r.addr));
  }

  // Error responses
  e.apb.read(0x80, &err);
  e.chk.expect(err, "unmapped read -> PSLVERR");
  e.apb.read(0x02, &err);
  e.chk.expect(err, "misaligned read -> PSLVERR");
  e.chk.expect(e.apb.write(reg::kId, 0), "write to RO -> PSLVERR");

  e.apb.write(reg::kNumRows, 1);
  e.apb.write(reg::kVecLen, 0);
  e.chk.expect(e.host.start(false), "START with VEC_LEN=0 -> PSLVERR");
  e.apb.write(reg::kVecLen, e.cfg.max_len + 1);
  e.chk.expect(e.host.start(false), "START with VEC_LEN>MaxLen -> PSLVERR");
  e.chk.expect(!(e.host.status() & reg::kStatusBusy), "rejected START does not set BUSY");

  e.apb.write(reg::kGammaIdx, e.cfg.max_len);
  e.chk.expect(e.apb.write(reg::kGammaData, 0), "GAMMA_DATA past MaxLen -> PSLVERR");

  // Busy protection: start with no input available -> core waits in LOAD
  const int len = 16;
  std::mt19937_64 rng(7);
  const auto gamma = unit_gamma(len, e.cfg);
  const auto row = gen_row(rng, len, Dist::Gauss, e.cfg);
  e.host.load_gamma(gamma);
  e.host.configure(len, eps_q(1e-5, e.cfg), 1);
  e.sink.clear();
  e.chk.expect(!e.host.start(false), "START ok");
  e.chk.expect((e.host.status() & reg::kStatusBusy) != 0, "BUSY while waiting for input");
  e.chk.expect(e.apb.write(reg::kVecLen, 8), "VEC_LEN write while busy -> PSLVERR");
  e.chk.expect(e.apb.write(reg::kGammaData, 0), "GAMMA_DATA write while busy -> PSLVERR");
  e.chk.expect(e.host.start(false), "START while busy -> PSLVERR");
  e.chk.expect(e.apb.read(reg::kVecLen) == uint32_t(len), "VEC_LEN unchanged");
  e.src.push_row(row);
  e.chk.expect(e.host.wait_done(false, 5000), "job completes after input arrives");
  e.host.clear_status();
  const auto yq = rmsnorm_fixed(row, gamma, inv_len_q(len), eps_q(1e-5, e.cfg), e.cfg);
  bool same = e.sink.beats().size() == size_t(len);
  for (int i = 0; same && i < len; ++i) same = e.sink.beats()[i].data == yq[i];
  e.chk.expect(same, "busy-protection job output bit-exact");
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
  AxisSource src(sim, rng, cfg.data_width);
  AxisSink sink(sim, rng, cfg.out_width);
  sim.add(&apb);
  sim.add(&src);
  sim.add(&sink);
  sim.reset();

  RmsnormHost host(sim, apb, cfg);
  Checker chk;
  FILE* csv = fopen(opt.csv.c_str(), "w");
  if (csv) fprintf(csv, "test,len,rows,hw_cycles,wall_cycles,max_abs_lsb,rmse_lsb,bias_lsb,snr_db,n_sat_ref,mismatches,pass\n");
  Env env{cfg, sim, apb, src, sink, host, chk, csv};

  printf("rmsnorm tb  seed=%" PRIu64 "\n", opt.seed);
  try {
    test_csr(env);

    // ---------------- directed ----------------
    printf("%s[directed]%s\n", C_HEAD, C_RST);
    const int n_small = std::min(64, cfg.max_len);
    const int n_mid = std::min(256, cfg.max_len);
    auto row_of = [](int n, int32_t v) { return std::vector<int32_t>(n, v); };
    const int32_t xmax = (1 << (cfg.data_width - 1)) - 1;
    const int32_t xmin = -(1 << (cfg.data_width - 1));

    std::vector<JobCase> directed;
    directed.push_back({"const_pos", {row_of(n_small, 100)}, unit_gamma(n_small, cfg)});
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
      r[n_mid / 3] = 1000;
      directed.push_back({"single_spike", {r}, unit_gamma(n_mid, cfg)});
    }
    {
      std::vector<int32_t> r(n_small);
      for (int i = 0; i < n_small; ++i) r[i] = (i & 1) ? -300 : 300;
      directed.push_back({"alternating", {r}, gen_gamma(rng, n_small, cfg)});
    }
    directed.push_back({"len1", {{5}}, unit_gamma(1, cfg)});
    directed.push_back({"len2", {{-7, 3}}, gen_gamma(rng, 2, cfg)});
    directed.push_back({"len_max", {gen_row(rng, cfg.max_len, Dist::Gauss, cfg)}, gen_gamma(rng, cfg.max_len, cfg)});
    {
      JobCase jc{"multi_row_mixed", {}, gen_gamma(rng, n_mid, cfg)};
      jc.rows = {gen_row(rng, n_mid, Dist::Gauss, cfg), gen_row(rng, n_mid, Dist::Tiny, cfg),
                 gen_row(rng, n_mid, Dist::Outlier, cfg), gen_row(rng, n_mid, Dist::Uniform, cfg)};
      directed.push_back(jc);
    }
    {
      JobCase jc{"backpressure_irq", {}, gen_gamma(rng, n_mid, cfg)};
      jc.rows = {gen_row(rng, n_mid, Dist::Gauss, cfg), gen_row(rng, n_mid, Dist::Gauss, cfg)};
      jc.src_valid_prob = 0.5;
      jc.sink_ready_prob = 0.3;
      jc.use_irq = true;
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

    // ---------------- random ----------------
    printf("%s[random]%s\n", C_HEAD, C_RST);
    const Dist dists[] = {Dist::Uniform, Dist::Gauss, Dist::Outlier, Dist::Tiny};
    std::uniform_int_distribution<int> len_dist(1, cfg.max_len);
    std::uniform_int_distribution<int> rows_dist(1, opt.quick ? 2 : 6);
    std::uniform_real_distribution<double> prob(0.3, 1.0);
    const int num_random = opt.quick ? std::min(opt.num_random, 4) : opt.num_random;
    for (int t = 0; t < num_random; ++t) {
      const Dist d = dists[t % 4];
      const int len = len_dist(rng);
      JobCase jc{std::string("rand_") + dist_name(d) + "_" + std::to_string(t), {}, gen_gamma(rng, len, cfg)};
      const int nrows = rows_dist(rng);
      for (int r = 0; r < nrows; ++r) jc.rows.push_back(gen_row(rng, len, d, cfg));
      jc.src_valid_prob = (t % 3 == 0) ? 1.0 : prob(rng);
      jc.sink_ready_prob = (t % 3 == 0) ? 1.0 : prob(rng);
      jc.use_irq = (t % 2) == 1;
      run_job(env, jc);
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
