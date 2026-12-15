// -----------------------------------------------------------------------------
// axis.h
//
// AXI4-Stream source (drives s_axis_*) and sink (accepts m_axis_*), carrying
// `lanes` elements per beat (element 0 in the LSBs). Both support random
// throttling to exercise back-pressure:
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
#include <stdexcept>
#include <vector>

#include "port_bits.h"
#include "sim.h"

struct AxisBeat {
  std::vector<int32_t> data;  // one entry per lane
  bool last;
};

class AxisSource : public Component {
 public:
  AxisSource(Sim& sim, std::mt19937_64& rng, int lanes, int data_width)
      : sim_(sim), rng_(rng), lanes_(lanes), width_(data_width) {}

  void set_valid_prob(double p) { valid_prob_ = p; }

  // row.size() must be a multiple of lanes. bad_last_at (element index) moves
  // TLAST to the beat containing that element to inject a protocol error.
  void push_row(const std::vector<int32_t>& row, int bad_last_at = -1) {
    if (row.size() % lanes_ != 0) throw std::runtime_error("AxisSource: row length not a multiple of lanes");
    const size_t nbeats = row.size() / lanes_;
    for (size_t b = 0; b < nbeats; ++b) {
      bool last = (b + 1 == nbeats);
      if (bad_last_at >= 0) last = (b == static_cast<size_t>(bad_last_at) / lanes_);
      q_.push_back({std::vector<int32_t>(row.begin() + b * lanes_, row.begin() + (b + 1) * lanes_), last});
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
      set_port(d->s_axis_tdata_i, pack_lanes(q_.front().data.data(), lanes_, width_));
      d->s_axis_tlast_i = q_.front().last;
    } else {
      set_port(d->s_axis_tdata_i, std::vector<uint32_t>{});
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
  int lanes_, width_;
  double valid_prob_ = 1.0;
  std::deque<AxisBeat> q_;
  bool valid_ = false;
  uint64_t sent_ = 0;
};

class AxisSink : public Component {
 public:
  AxisSink(Sim& sim, std::mt19937_64& rng, int lanes, int data_width)
      : sim_(sim), rng_(rng), lanes_(lanes), width_(data_width) {}

  void set_ready_prob(double p) { ready_prob_ = p; }

  std::vector<AxisBeat>& beats() { return beats_; }
  void clear() { beats_.clear(); }
  uint64_t protocol_errors() const { return proto_err_; }

  // Flatten received beats into elements.
  std::vector<int32_t> elements() const {
    std::vector<int32_t> out;
    for (const auto& b : beats_) out.insert(out.end(), b.data.begin(), b.data.end());
    return out;
  }

  void drive() override {
    ready_ = coin_(rng_) < ready_prob_;
    sim_.dut()->m_axis_tready_i = ready_;
  }

  void sample() override {
    auto* d = sim_.dut();
    const std::vector<uint32_t> raw = get_port(d->m_axis_tdata_o, words_for(lanes_ * width_));
    const bool valid = d->m_axis_tvalid_o;
    const bool last = d->m_axis_tlast_o;

    if (pending_ && (!valid || raw != pend_data_ || last != pend_last_)) {
      if (proto_err_ < 5)
        fprintf(stderr, "[axis_sink] cycle %llu: output changed while stalled\n",
                (unsigned long long)sim_.cycle());
      ++proto_err_;
    }
    if (valid && ready_) {
      beats_.push_back({unpack_lanes(raw, lanes_, width_), last});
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
  Sim& sim_;
  std::mt19937_64& rng_;
  std::uniform_real_distribution<double> coin_{0.0, 1.0};
  int lanes_, width_;
  double ready_prob_ = 1.0;
  bool ready_ = false;
  std::vector<AxisBeat> beats_;
  bool pending_ = false;
  std::vector<uint32_t> pend_data_;
  bool pend_last_ = false;
  uint64_t proto_err_ = 0;
};
