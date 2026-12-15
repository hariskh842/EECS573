"""Bit-exact Python/NumPy mirror of the C++ model (model/rmsnorm_model.h).

Used by the LLM experiments to run real activations through any design point.
scripts/llm/check_model.py verifies it against the C++ model bit for bit.

Integers that can exceed 64 bits (sum * inv_len) are handled as Python ints per
row; per-element work is vectorised with int64 (products stay below 2^63 for
the supported widths).
"""
import importlib.util
import math
import os
from dataclasses import dataclass, field

import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("gen_rsqrt_tables",
                                               os.path.join(_HERE, "..", "gen_rsqrt_tables.py"))
_tables = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_tables)

INV_LEN_FRAC = 31
PWL_C1_FRAC = 16

# Makefile variable -> Cfg field
_KNOB_MAP = {
    "DATA_WIDTH": "data_width", "GAMMA_WIDTH": "gamma_width", "GAMMA_FRAC": "gamma_frac",
    "OUT_WIDTH": "out_width", "OUT_FRAC": "out_frac", "MAX_LEN": "max_len", "MS_FRAC": "ms_frac",
    "MANT_FRAC": "mant_frac", "Y_FRAC": "y_frac", "LUT_ADDR_WIDTH": "lut_addr_width",
    "NR_ITERS": "nr_iters", "RSQRT_IMPL": "rsqrt_impl", "PWL_ADDR_WIDTH": "pwl_addr_width",
    "GAMMA_EN": "gamma_en", "LANES": "lanes", "NUM_BUFS": "num_bufs", "SQ_DROP": "sq_drop",
    "IN_FRAC": "in_frac", "LUT_POLICY": "lut_policy",
}


@dataclass
class Cfg:
    data_width: int = 16
    gamma_width: int = 16
    gamma_frac: int = 12
    out_width: int = 16
    out_frac: int = 10
    max_len: int = 1024
    ms_frac: int = 16
    mant_frac: int = 14
    y_frac: int = 15
    lut_addr_width: int = 6
    nr_iters: int = 1
    rsqrt_impl: int = 0
    pwl_addr_width: int = 5
    gamma_en: int = 1
    lanes: int = 1
    num_bufs: int = 1
    sq_drop: int = 0
    in_frac: int = 8
    lut_policy: str = "mid"
    _lut: list = field(default=None, repr=False)
    _pwl: list = field(default=None, repr=False)

    @classmethod
    def from_knobs(cls, knobs, **overrides):
        c = cls()
        for k, v in {**knobs, **overrides}.items():
            name = _KNOB_MAP.get(k, k)
            setattr(c, name, v if name == "lut_policy" else int(v))
        return c

    # derived (mirror RmsCfg)
    @property
    def y_width(self): return self.y_frac + 1
    @property
    def mant_width(self): return self.mant_frac + 2
    @property
    def ms_width(self): return 2 * self.data_width + self.ms_frac + 1
    @property
    def shift_base(self): return self.y_frac + self.gamma_frac - self.out_frac
    @property
    def mean_shift(self): return INV_LEN_FRAC - self.ms_frac - 2 * self.sq_drop

    @property
    def lut(self):
        if self._lut is None:
            self._lut = _tables.lut_entries(self.lut_addr_width, self.y_frac, self.lut_policy)
        return self._lut

    @property
    def pwl(self):
        if self._pwl is None:
            self._pwl = _tables.pwl_entries(self.pwl_addr_width, self.y_frac, PWL_C1_FRAC)
        return self._pwl


@dataclass
class StatCfg:
    stride_log2: int = 0
    stat_len: int = 0

    def mask(self, n):
        i = np.arange(n)
        m = (i & ((1 << self.stride_log2) - 1)) == 0
        if self.stat_len:
            m &= i < self.stat_len
        return m

    def count(self, n):
        return int(self.mask(n).sum())


# ---------------------------------------------------------------------------- host helpers
def inv_len_q(n):
    return ((1 << INV_LEN_FRAC) + n // 2) // n


def eps_q_shift(eps_real, shift, c):
    v = math.floor(eps_real * math.ldexp(1.0, 2 * shift + c.ms_frac) + 0.5)
    return int(min(max(v, 0), 4294967295))


def max_shift_for_eps(eps_real, c):
    if eps_real <= 0:
        return 64
    return int(math.floor((32.0 - c.ms_frac - math.log2(eps_real)) / 2.0)) - 1


def quantize(v, frac, width):
    """Round-half-up to `frac` fraction bits and saturate to signed `width` (vectorised)."""
    hi = (1 << (width - 1)) - 1
    lo = -(1 << (width - 1))
    q = np.floor(np.asarray(v, dtype=np.float64) * math.ldexp(1.0, frac) + 0.5)
    return np.clip(q, lo, hi).astype(np.int64)


def row_scale_shift(x, data_width):
    """Per-row power-of-two input scaling (rows = last axis); mirrors rmsnorm_stimulus.h."""
    mx = np.max(np.abs(x), axis=-1)
    lim = math.ldexp(1.0, data_width - 1) - 1.0
    s = np.zeros(mx.shape, dtype=np.int64)
    nz = mx > 0
    s[nz] = np.floor(np.log2(lim / mx[nz])).astype(np.int64)
    # step down while rounding would overflow
    while True:
        over = nz & (np.floor(mx * np.ldexp(1.0, s) + 0.5) > lim)
        if not over.any():
            break
        s[over] -= 1
    return s


# ---------------------------------------------------------------------------- rsqrt
def _nr_refine(y, m, c):
    y_max = (1 << c.y_width) - 1
    three = 3 << c.y_frac
    for _ in range(c.nr_iters):
        y2 = (y * y) >> c.y_frac
        t = (m * y2) >> c.mant_frac
        h = 0 if t >= three else three - t
        y = min((y * h) >> (c.y_frac + 1), y_max)
    return y


def fisr_magic(fw):
    return (63322 << (fw - 15)) if fw >= 15 else ((63322 + (1 << (14 - fw))) >> (15 - fw))


def _fisr_seed(m, c):
    fw = c.mant_frac
    fmask = (1 << fw) - 1
    e = (m >> (fw + 1)) & 1
    f = ((m >> 1) & fmask) if e else (m & fmask)
    j = fisr_magic(fw) - (((e << fw) | f) >> 1)
    val = ((1 << fw) | (j & fmask)) << (j >> fw)
    sh = c.y_frac - fw - 2
    y = (val << sh) if sh >= 0 else (val >> -sh)
    return min(y, (1 << c.y_width) - 1)


def _pwl_eval(m, c):
    lo_bits = c.mant_width - c.pwl_addr_width
    idx = m >> lo_bits
    dm = m & ((1 << lo_bits) - 1)
    c0, c1 = c.pwl[idx]
    corr = (c1 * dm) >> (c.mant_frac + PWL_C1_FRAC - c.y_frac)
    return 0 if corr >= c0 else c0 - corr


def _serial_eval(m, c):
    sf = c.y_frac + 1
    s = math.isqrt(m << (2 * sf - c.mant_frac))
    return min((1 << (c.y_frac + sf)) // s, (1 << c.y_width) - 1)


def rsqrt_mant(m, c):
    if c.rsqrt_impl == 0:
        return _nr_refine(c.lut[m >> (c.mant_width - c.lut_addr_width)], m, c)
    if c.rsqrt_impl == 1:
        return _nr_refine(_fisr_seed(m, c), m, c)
    if c.rsqrt_impl == 2:
        return _pwl_eval(m, c)
    return _serial_eval(m, c)


def rsqrt_fixed(u, c):
    """Returns (mant, exp, zero) exactly like rmsnorm::rsqrt_fixed."""
    if u == 0:
        return 0, 0, True
    even_idx = (u.bit_length() - 1) & ~1
    k = (even_idx - c.ms_frac) // 2
    m = (u >> (even_idx - c.mant_frac)) if even_idx >= c.mant_frac else (u << (c.mant_frac - even_idx))
    return rsqrt_mant(m, c), k, False


# ---------------------------------------------------------------------------- RMSNorm
def sq_operand(x, c):
    if c.sq_drop == 0:
        return x
    return (x + (1 << (c.sq_drop - 1))) >> c.sq_drop


def rmsnorm_fixed(x_int, gamma_int, inv_len, eps_reg, c, stat=None):
    """Bit-exact fixed-point RMSNorm of rows.

    x_int    : int64 array [R, N]
    gamma_int: int64 array [N] (ignored when c.gamma_en == 0)
    inv_len  : int, INV_LEN register (= inv_len_q(stat.count(N)))
    eps_reg  : int or int array [R] (EPS register per row)
    Returns (y_int [R, N] int64, shifts [R], mants [R]).
    """
    x_int = np.asarray(x_int, dtype=np.int64)
    if x_int.ndim == 1:
        x_int = x_int[None, :]
    R, N = x_int.shape
    stat = stat or StatCfg()
    mask = stat.mask(N)
    xs = sq_operand(x_int, c)
    acc = np.where(mask[None, :], xs * xs, 0).sum(axis=1)           # <= 2^40: fits int64
    eps_arr = np.broadcast_to(np.asarray(eps_reg, dtype=np.int64), (R,))
    ms_mask = (1 << c.ms_width) - 1
    mants = np.zeros(R, dtype=np.int64)
    shifts = np.zeros(R, dtype=np.int64)
    for r in range(R):
        ms = (((int(acc[r]) * inv_len) >> c.mean_shift) + int(eps_arr[r])) & ms_mask
        mant, k, _ = rsqrt_fixed(ms, c)
        mants[r] = mant
        shifts[r] = c.shift_base + k
    if np.any(shifts < 1):
        raise ValueError("non-positive output shift")
    g = (np.asarray(gamma_int, dtype=np.int64) if c.gamma_en else np.full(N, 1 << c.gamma_frac, dtype=np.int64))
    p2 = x_int * mants[:, None] * g[None, :]
    rnd = (p2 + (np.int64(1) << (shifts[:, None] - 1))) >> shifts[:, None]
    lo, hi = -(1 << (c.out_width - 1)), (1 << (c.out_width - 1)) - 1
    return np.clip(rnd, lo, hi), shifts, mants


def rmsnorm_float_rows(x, weight, eps):
    """Float64 reference: x / sqrt(mean(x^2) + eps) * weight (rows = last axis)."""
    x = np.asarray(x, dtype=np.float64)
    return x / np.sqrt(np.mean(x * x, axis=-1, keepdims=True) + eps) * weight


def rmsnorm_emulate(x, weight, eps, c, stat=None):
    """Run real-valued rows through the hardware model with host-side scaling.

    Returns (y float64 [R, N], info dict). When c.gamma_en == 0 the hardware
    outputs x/rms and gamma is applied afterwards in float (folded into the
    next layer's weights).
    """
    x = np.asarray(x, dtype=np.float64)
    R, N = x.shape
    stat = stat or StatCfg()
    s = np.minimum(row_scale_shift(x, c.data_width), max_shift_for_eps(eps, c))
    x_int = np.clip(np.floor(x * np.ldexp(1.0, s)[:, None] + 0.5),
                    -(1 << (c.data_width - 1)), (1 << (c.data_width - 1)) - 1).astype(np.int64)
    eps_reg = np.array([eps_q_shift(eps, int(si), c) for si in s], dtype=np.int64)
    g_int = quantize(weight, c.gamma_frac, c.gamma_width)
    inv_len = inv_len_q(stat.count(N))
    y_int, _, _ = rmsnorm_fixed(x_int, g_int, inv_len, eps_reg, c, stat)
    y = y_int.astype(np.float64) / math.ldexp(1.0, c.out_frac)
    if not c.gamma_en:
        y = y * np.asarray(weight, dtype=np.float64)
    lim = (1 << (c.out_width - 1)) - 1
    info = {
        "out_sat_frac": float(np.mean(np.abs(y_int) >= lim)),
        "gamma_sat_frac": float(np.mean(np.abs(g_int) >= (1 << (c.gamma_width - 1)) - 1)) if c.gamma_en else 0.0,
    }
    return y, info
