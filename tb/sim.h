// -----------------------------------------------------------------------------
// sim.h
//
// Minimal cycle-based simulation kernel around the Verilated DUT.
//
// Each Sim::step() is one clock cycle:
//   1. every component drive()s DUT inputs   (clock low, after previous edge)
//   2. eval()                                (combinational settle)
//   3. every component sample()s DUT outputs (handshakes observed pre-edge)
//   4. rising edge, eval()
//
// This ordering gives the same semantics as a synchronous testbench that
// drives on the falling edge and samples just before the rising edge, so
// valid/ready handshakes are counted exactly as the RTL sees them.
// -----------------------------------------------------------------------------
#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "Vrmsnorm_top.h"
#include "port_bits.h"
#include "verilated.h"
#if VM_TRACE
#include "verilated_vcd_c.h"
#endif

class Component {
 public:
  virtual ~Component() = default;
  virtual void drive() = 0;   // set DUT inputs for this cycle
  virtual void sample() = 0;  // observe DUT outputs before the rising edge
};

class Sim {
 public:
  Sim(int argc, char** argv, bool trace, const std::string& trace_path)
      : ctx_(new VerilatedContext) {
    ctx_->commandArgs(argc, argv);
    dut_.reset(new Vrmsnorm_top(ctx_.get()));
#if VM_TRACE
    if (trace) {
      ctx_->traceEverOn(true);
      tfp_.reset(new VerilatedVcdC);
      dut_->trace(tfp_.get(), 99);
      tfp_->open(trace_path.c_str());
    }
#else
    (void)trace;
    (void)trace_path;
#endif
    dut_->clk_i = 0;
    dut_->rst_ni = 1;
    idle_inputs();
    dut_->eval();
  }

  ~Sim() {
#if VM_TRACE
    if (tfp_) tfp_->close();
#endif
    dut_->final();
  }

  Vrmsnorm_top* dut() { return dut_.get(); }
  uint64_t cycle() const { return cycle_; }
  void add(Component* c) { comps_.push_back(c); }

  void reset(int cycles = 5) {
    dut_->rst_ni = 0;
    for (int i = 0; i < cycles; ++i) step();
    dut_->rst_ni = 1;
    step();
  }

  void step() {
    for (auto* c : comps_) c->drive();
    dut_->clk_i = 0;
    dut_->eval();
    for (auto* c : comps_) c->sample();
    dump();
    ctx_->timeInc(5);
    dut_->clk_i = 1;
    dut_->eval();
    dump();
    ctx_->timeInc(5);
    ++cycle_;
  }

  void run(uint64_t n) { for (uint64_t i = 0; i < n; ++i) step(); }

 private:
  void idle_inputs() {
    dut_->psel_i = 0;
    dut_->penable_i = 0;
    dut_->pwrite_i = 0;
    dut_->paddr_i = 0;
    dut_->pwdata_i = 0;
    dut_->s_axis_tvalid_i = 0;
    set_port(dut_->s_axis_tdata_i, std::vector<uint32_t>{});
    dut_->s_axis_tlast_i = 0;
    dut_->m_axis_tready_i = 0;
  }

  void dump() {
#if VM_TRACE
    if (tfp_) tfp_->dump(ctx_->time());
#endif
  }

  std::unique_ptr<VerilatedContext> ctx_;
  std::unique_ptr<Vrmsnorm_top> dut_;
#if VM_TRACE
  std::unique_ptr<VerilatedVcdC> tfp_;
#endif
  std::vector<Component*> comps_;
  uint64_t cycle_ = 0;
};
