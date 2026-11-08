// -----------------------------------------------------------------------------
// apb_master.h
//
// APB3 master bus-functional model (the host CPU's bus port).
//
//   cycle 0 : SETUP  - PSEL=1, PENABLE=0, address/data/direction valid
//   cycle 1+: ACCESS - PENABLE=1, held until PREADY=1
//
// read()/write() are blocking: they advance the simulation (and therefore all
// other components, e.g. the stream drivers) until the transfer completes.
// -----------------------------------------------------------------------------
#pragma once

#include <cstdint>
#include <stdexcept>

#include "sim.h"

class ApbMaster : public Component {
 public:
  explicit ApbMaster(Sim& sim) : sim_(sim) {}

  struct Result {
    uint32_t rdata;
    bool slverr;
  };

  Result transfer(bool write, uint32_t addr, uint32_t wdata, uint64_t timeout = 1000) {
    write_ = write;
    addr_ = addr;
    wdata_ = wdata;
    phase_ = Phase::Setup;
    done_ = false;
    for (uint64_t i = 0; !done_; ++i) {
      if (i > timeout) throw std::runtime_error("APB transfer timeout");
      sim_.step();
    }
    ++num_transfers_;
    return {rdata_, slverr_};
  }

  uint32_t read(uint32_t addr, bool* slverr = nullptr) {
    Result r = transfer(false, addr, 0);
    if (slverr) *slverr = r.slverr;
    return r.rdata;
  }

  bool write(uint32_t addr, uint32_t data) {  // returns PSLVERR
    return transfer(true, addr, data).slverr;
  }

  uint64_t num_transfers() const { return num_transfers_; }

  void drive() override {
    auto* d = sim_.dut();
    switch (phase_) {
      case Phase::Idle:
        d->psel_i = 0;
        d->penable_i = 0;
        break;
      case Phase::Setup:
        d->psel_i = 1;
        d->penable_i = 0;
        d->pwrite_i = write_;
        d->paddr_i = addr_;
        d->pwdata_i = write_ ? wdata_ : 0;
        break;
      case Phase::Access:
        d->psel_i = 1;
        d->penable_i = 1;
        break;
    }
  }

  void sample() override {
    auto* d = sim_.dut();
    switch (phase_) {
      case Phase::Setup:
        phase_ = Phase::Access;
        break;
      case Phase::Access:
        if (d->pready_o) {
          rdata_ = d->prdata_o;
          slverr_ = d->pslverr_o;
          done_ = true;
          phase_ = Phase::Idle;
        }
        break;
      default:
        break;
    }
  }

 private:
  enum class Phase { Idle, Setup, Access };
  Sim& sim_;
  Phase phase_ = Phase::Idle;
  bool write_ = false;
  uint32_t addr_ = 0, wdata_ = 0, rdata_ = 0;
  bool slverr_ = false, done_ = false;
  uint64_t num_transfers_ = 0;
};
