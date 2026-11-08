// -----------------------------------------------------------------------------
// rmsnorm_host.h
//
// "Host CPU" driver for the RMSNorm accelerator: the same sequence of register
// accesses a firmware driver would perform. Everything goes through the APB
// BFM so bus timing is cycle accurate.
//
//   1. probe()           read ID + HW_PARAMS, check against compiled config
//   2. load_gamma()      GAMMA_IDX=0, then N x GAMMA_DATA writes
//   3. configure()       VEC_LEN, INV_LEN (=1/N computed on the host), EPS, NUM_ROWS
//   4. start()           CTRL.START (+ IRQ_EN)
//   5. wait_done()       poll STATUS.DONE, or wait for irq_o
//   6. clear_status()    W1C DONE/ERR
// -----------------------------------------------------------------------------
#pragma once

#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <vector>

#include "apb_master.h"
#include "rmsnorm_model.h"
#include "sim.h"

namespace reg {
constexpr uint32_t kCtrl = 0x00, kStatus = 0x04, kVecLen = 0x08, kInvLen = 0x0C, kEps = 0x10,
                   kNumRows = 0x14, kGammaIdx = 0x18, kGammaData = 0x1C, kCycles = 0x20,
                   kDbgRsqrt = 0x24, kHwParams0 = 0x28, kHwParams1 = 0x2C, kHwParams2 = 0x30,
                   kId = 0x34;
constexpr uint32_t kCtrlStart = 1u << 0, kCtrlIrqEn = 1u << 1;
constexpr uint32_t kStatusBusy = 1u << 0, kStatusDone = 1u << 1, kStatusErr = 1u << 2;
constexpr uint32_t kIdValue = 0x524D5301;
}  // namespace reg

class RmsnormHost {
 public:
  RmsnormHost(Sim& sim, ApbMaster& apb, const RmsCfg& cfg) : sim_(sim), apb_(apb), cfg_(cfg) {}

  // Returns an empty string on success, otherwise a description of the mismatch.
  std::string probe() {
    const uint32_t id = apb_.read(reg::kId);
    if (id != reg::kIdValue) return "bad ID register";
    const uint32_t p0 = apb_.read(reg::kHwParams0);
    const uint32_t p1 = apb_.read(reg::kHwParams1);
    const uint32_t p2 = apb_.read(reg::kHwParams2);
    auto b = [](uint32_t w, int i) { return static_cast<int>((w >> (8 * i)) & 0xFF); };
    int max_len_log2 = 0;
    while ((1 << max_len_log2) < cfg_.max_len) ++max_len_log2;
    char buf[256];
    snprintf(buf, sizeof(buf),
             "HW: DW=%d GF=%d OF=%d MS=%d MF=%d LUT=%d NR=%d LEN=2^%d YF=%d OW=%d GW=%d",
             b(p0, 0), b(p0, 1), b(p0, 2), b(p0, 3), b(p1, 0), b(p1, 1), b(p1, 2), b(p1, 3),
             b(p2, 2), b(p2, 1), b(p2, 0));
    hw_desc_ = buf;
    if (b(p0, 0) != cfg_.data_width || b(p0, 1) != cfg_.gamma_frac || b(p0, 2) != cfg_.out_frac ||
        b(p0, 3) != cfg_.ms_frac || b(p1, 0) != cfg_.mant_frac || b(p1, 1) != cfg_.lut_addr_width ||
        b(p1, 2) != cfg_.nr_iters || b(p1, 3) != max_len_log2 || b(p2, 0) != cfg_.gamma_width ||
        b(p2, 1) != cfg_.out_width || b(p2, 2) != cfg_.y_frac)
      return "HW_PARAMS do not match compiled model config: " + hw_desc_;
    return "";
  }
  const std::string& hw_desc() const { return hw_desc_; }

  void load_gamma(const std::vector<int32_t>& gamma) {
    check(!apb_.write(reg::kGammaIdx, 0), "GAMMA_IDX write");
    const uint32_t m = (cfg_.gamma_width >= 32) ? 0xFFFFFFFFu : ((1u << cfg_.gamma_width) - 1);
    for (int32_t g : gamma) check(!apb_.write(reg::kGammaData, static_cast<uint32_t>(g) & m), "GAMMA_DATA write");
  }

  void configure(uint32_t len, uint32_t eps_reg, uint32_t rows) {
    check(!apb_.write(reg::kVecLen, len), "VEC_LEN write");
    check(!apb_.write(reg::kInvLen, rmsnorm::inv_len_q(len)), "INV_LEN write");
    check(!apb_.write(reg::kEps, eps_reg), "EPS write");
    check(!apb_.write(reg::kNumRows, rows), "NUM_ROWS write");
  }

  // Returns PSLVERR of the START write.
  bool start(bool irq_en) {
    return apb_.write(reg::kCtrl, reg::kCtrlStart | (irq_en ? reg::kCtrlIrqEn : 0));
  }

  // Wait for completion. Returns false on timeout.
  bool wait_done(bool use_irq, uint64_t timeout_cycles) {
    const uint64_t t0 = sim_.cycle();
    while (sim_.cycle() - t0 < timeout_cycles) {
      if (use_irq) {
        sim_.step();
        if (sim_.dut()->irq_o) return true;
      } else {
        if (apb_.read(reg::kStatus) & reg::kStatusDone) return true;
        sim_.run(poll_interval_);
      }
    }
    return false;
  }

  uint32_t status() { return apb_.read(reg::kStatus); }
  void clear_status() { apb_.write(reg::kStatus, reg::kStatusDone | reg::kStatusErr); }
  uint32_t cycles() { return apb_.read(reg::kCycles); }
  uint32_t dbg_rsqrt() { return apb_.read(reg::kDbgRsqrt); }
  void set_poll_interval(int n) { poll_interval_ = n; }

 private:
  static void check(bool ok, const char* what) {
    if (!ok) throw std::runtime_error(std::string("unexpected PSLVERR: ") + what);
  }

  Sim& sim_;
  ApbMaster& apb_;
  RmsCfg cfg_;
  std::string hw_desc_;
  int poll_interval_ = 16;
};
