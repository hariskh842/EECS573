// -----------------------------------------------------------------------------
// axis.h
//
// AXI4-Stream source (drives s_axis_*) and sink (accepts m_axis_*).
// Both support random throttling to exercise back-pressure:
//   source: valid_prob - probability of presenting the next beat in a cycle
//   sink:   ready_prob - probability of asserting TREADY in a cycle
// The sink also checks the AXIS rule that TDATA/TLAST stay stable while
// TVALID is high and the beat has not been accepted.
// -----------------------------------------------------------------------------
#pragma once

#include <cstdint>
#include <cstdio>
#include <deque>
#include <random>
#include <vector>

#include "sim.h"

struct AxisBeat {
  int32_t data;
  bool last;
};

class AxisSource : public Component {
 public:
  AxisSource(Sim& sim, std::mt19937_64& rng, int data_width)
      : sim_(sim), rng_(rng), mask_((data_width >= 32) ? 0xFFFFFFFFu : ((1u << data_width) - 1)) {}

  void set_valid_prob(double p) { valid_prob_ = p; }

  void push_row(const std::vector<int32_t>& row, int bad_last_at = -1) {
    for (size_t i = 0; i < row.size(); ++i) {
      bool last = (i + 1 == row.size());
      if (bad_last_at >= 0) last = (static_cast<int>(i) == bad_last_at);
      q_.push_back({row[i], last});
    }
  }

  bool empty() const { return q_.empty() && !valid_; }
  uint64_t beats_sent() const { return sent_; }

  void drive() override {
    auto* d = sim_.dut();
    if (!valid_ && !q_.empty() && coin_(rng_) < valid_prob_) {
      valid_ = true;  // once asserted, held until accepted (AXIS rule)
    }
    d->s_axis_tvalid_i = valid_;
    if (valid_) {
      d->s_axis_tdata_i = static_cast<uint32_t>(q_.front().data) & mask_;
      d->s_axis_tlast_i = q_.front().last;
    } else {
      d->s_axis_tdata_i = 0;
      d->s_axis_tlast_i = 0;
    }
  }

  void sample() override {
    auto* d = sim_.dut();
    if (valid_ && d->s_axis_tready_o) {
      q_.pop_front();
      valid_ = false;
      ++sent_;
    }
  }

 private:
  Sim& sim_;
  std::mt19937_64& rng_;
  std::uniform_real_distribution<double> coin_{0.0, 1.0};
  uint32_t mask_;
  double valid_prob_ = 1.0;
  std::deque<AxisBeat> q_;
  bool valid_ = false;
  uint64_t sent_ = 0;
};

class AxisSink : public Component {
 public:
  AxisSink(Sim& sim, std::mt19937_64& rng, int data_width)
      : sim_(sim), rng_(rng), width_(data_width) {}

  void set_ready_prob(double p) { ready_prob_ = p; }

  std::vector<AxisBeat>& beats() { return beats_; }
  void clear() { beats_.clear(); }
  uint64_t protocol_errors() const { return proto_err_; }

  void drive() override {
    ready_ = coin_(rng_) < ready_prob_;
    sim_.dut()->m_axis_tready_i = ready_;
  }

  void sample() override {
    auto* d = sim_.dut();
    const uint32_t raw = d->m_axis_tdata_o;
    const bool valid = d->m_axis_tvalid_o;
    const bool last = d->m_axis_tlast_o;

    if (pending_ && (!valid || raw != pend_data_ || last != pend_last_)) {
      if (proto_err_ < 5)
        fprintf(stderr, "[axis_sink] cycle %llu: output changed while stalled\n",
                (unsigned long long)sim_.cycle());
      ++proto_err_;
    }
    if (valid && ready_) {
      beats_.push_back({sign_extend(raw), last});
      pending_ = false;
    } else if (valid) {
      pending_ = true;
      pend_data_ = raw;
      pend_last_ = last;
    } else {
      pending_ = false;
    }
  }

 private:
  int32_t sign_extend(uint32_t v) const {
    if (width_ >= 32) return static_cast<int32_t>(v);
    const uint32_t m = 1u << (width_ - 1);
    v &= (1u << width_) - 1;
    return static_cast<int32_t>((v ^ m) - m);
  }

  Sim& sim_;
  std::mt19937_64& rng_;
  std::uniform_real_distribution<double> coin_{0.0, 1.0};
  int width_;
  double ready_prob_ = 1.0;
  bool ready_ = false;
  std::vector<AxisBeat> beats_;
  bool pending_ = false;
  uint32_t pend_data_ = 0;
  bool pend_last_ = false;
  uint64_t proto_err_ = 0;
};
