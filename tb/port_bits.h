// -----------------------------------------------------------------------------
// port_bits.h
//
// Read/write Verilator ports of any width through a little-endian vector of
// 32-bit words. Ports up to 64 bits are C++ integers; wider ports are
// VlWide<N> arrays, so overloads pick the right access at compile time.
// Lane j of an L-lane stream occupies bits [j*W +: W].
// -----------------------------------------------------------------------------
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "verilated.h"

template <typename T>
inline void set_port(T& port, const std::vector<uint32_t>& w) {
  uint64_t v = w.empty() ? 0 : w[0];
  if (w.size() > 1) v |= uint64_t{w[1]} << 32;
  port = static_cast<T>(v);
}

template <std::size_t N>
inline void set_port(VlWide<N>& port, const std::vector<uint32_t>& w) {
  for (std::size_t i = 0; i < N; ++i) port[i] = (i < w.size()) ? w[i] : 0;
}

template <typename T>
inline std::vector<uint32_t> get_port(const T& port, std::size_t nwords) {
  const uint64_t v = static_cast<uint64_t>(port);
  std::vector<uint32_t> w(nwords, 0);
  if (nwords > 0) w[0] = static_cast<uint32_t>(v);
  if (nwords > 1) w[1] = static_cast<uint32_t>(v >> 32);
  return w;
}

template <std::size_t N>
inline std::vector<uint32_t> get_port(const VlWide<N>& port, std::size_t nwords) {
  std::vector<uint32_t> w(nwords, 0);
  for (std::size_t i = 0; i < nwords && i < N; ++i) w[i] = port[i];
  return w;
}

// Pack lanes of `width` bits (two's complement truncated) into words.
inline std::vector<uint32_t> pack_lanes(const int32_t* vals, int lanes, int width) {
  std::vector<uint32_t> w((lanes * width + 31) / 32, 0);
  for (int j = 0; j < lanes; ++j) {
    const uint32_t v = static_cast<uint32_t>(vals[j]);
    for (int b = 0; b < width; ++b) {
      if ((v >> b) & 1u) {
        const int bit = j * width + b;
        w[bit / 32] |= 1u << (bit % 32);
      }
    }
  }
  return w;
}

// Unpack lanes of `width` bits, sign-extending each.
inline std::vector<int32_t> unpack_lanes(const std::vector<uint32_t>& w, int lanes, int width) {
  std::vector<int32_t> out(lanes);
  for (int j = 0; j < lanes; ++j) {
    uint32_t v = 0;
    for (int b = 0; b < width; ++b) {
      const int bit = j * width + b;
      if ((w[bit / 32] >> (bit % 32)) & 1u) v |= 1u << b;
    }
    if (width < 32 && ((v >> (width - 1)) & 1u)) v |= ~((1u << width) - 1u);
    out[j] = static_cast<int32_t>(v);
  }
  return out;
}

inline std::size_t words_for(int bits) { return static_cast<std::size_t>((bits + 31) / 32); }
