"""Design points for the RMSNorm ablation study.

Each point is the baseline with one axis changed (one-factor-at-a-time), plus a
few combined points for the Pareto front. Knob names are Makefile variables;
anything not listed takes the Makefile default (= the baseline).

Axes
  A  1/sqrt unit           RSQRT_IMPL, LUT_ADDR_WIDTH, NR_ITERS, PWL_ADDR_WIDTH
  B  statistics            SQ_DROP (hardware); stride / partial length are runtime
                           STAT_CFG settings evaluated by the model and LLM scripts
  C  dataflow              LANES, NUM_BUFS
  D  gamma                 GAMMA_EN
  E  precision             DATA_WIDTH, MS_FRAC, MANT_FRAC, Y_FRAC
  X  combinations
"""

BASELINE = {}

POINTS = [
    # name               axis  label                              knobs
    ("base",              "-", "Baseline (LUT6+NR1, 1 lane)",     {}),

    # ---- A: reciprocal square root -------------------------------------------
    ("a_lut6_nr0",        "A", "LUT6, no NR",                     {"NR_ITERS": 0}),
    ("a_lut6_nr2",        "A", "LUT6 + 2 NR",                     {"NR_ITERS": 2}),
    ("a_lut4_nr1",        "A", "LUT4 + 1 NR",                     {"LUT_ADDR_WIDTH": 4}),
    ("a_lut4_nr2",        "A", "LUT4 + 2 NR",                     {"LUT_ADDR_WIDTH": 4, "NR_ITERS": 2}),
    ("a_lut8_nr1",        "A", "LUT8 + 1 NR",                     {"LUT_ADDR_WIDTH": 8}),
    ("a_fisr_nr1",        "A", "Fast inv-sqrt + 1 NR",            {"RSQRT_IMPL": 1}),
    ("a_fisr_nr2",        "A", "Fast inv-sqrt + 2 NR",            {"RSQRT_IMPL": 1, "NR_ITERS": 2}),
    ("a_pwl4",            "A", "PWL, 12 segments",                {"RSQRT_IMPL": 2, "PWL_ADDR_WIDTH": 4}),
    ("a_pwl5",            "A", "PWL, 24 segments",                {"RSQRT_IMPL": 2, "PWL_ADDR_WIDTH": 5}),
    ("a_pwl6",            "A", "PWL, 48 segments",                {"RSQRT_IMPL": 2, "PWL_ADDR_WIDTH": 6}),
    ("a_serial",          "A", "Bit-serial sqrt + divide",        {"RSQRT_IMPL": 3}),

    # ---- B: statistics (hardware part) ---------------------------------------
    ("b_sqdrop2",         "B", "Squares of x>>2",                 {"SQ_DROP": 2}),
    ("b_sqdrop4",         "B", "Squares of x>>4",                 {"SQ_DROP": 4}),
    ("b_sqdrop6",         "B", "Squares of x>>6",                 {"SQ_DROP": 6}),

    # ---- C: dataflow -----------------------------------------------------------
    ("c_l2",              "C", "2 lanes",                         {"LANES": 2}),
    ("c_l4",              "C", "4 lanes",                         {"LANES": 4}),
    ("c_l8",              "C", "8 lanes",                         {"LANES": 8}),
    ("c_b2",              "C", "Double-buffered",                 {"NUM_BUFS": 2}),
    ("c_l4_b2",           "C", "4 lanes, double-buffered",        {"LANES": 4, "NUM_BUFS": 2}),
    ("c_l8_b2",           "C", "8 lanes, double-buffered",        {"LANES": 8, "NUM_BUFS": 2}),
    ("c_l2_b2",           "C", "2 lanes, double-buffered",        {"LANES": 2, "NUM_BUFS": 2}),
    ("c_b2_serial",       "C", "Double-buffered, bit-serial",     {"NUM_BUFS": 2, "RSQRT_IMPL": 3}),

    # ---- D: gamma --------------------------------------------------------------
    ("d_nogamma",         "D", "Gamma folded (no multiplier)",    {"GAMMA_EN": 0}),
    ("d_nogamma_l8",      "D", "Gamma folded, 8 lanes",           {"GAMMA_EN": 0, "LANES": 8}),

    # ---- E: precision ----------------------------------------------------------
    ("e_dw12",            "E", "12-bit input",                    {"DATA_WIDTH": 12, "IN_FRAC": 6}),
    ("e_dw8",             "E", "8-bit input",                     {"DATA_WIDTH": 8, "IN_FRAC": 4}),
    ("e_ms8",             "E", "Mean-square 8 frac bits",         {"MS_FRAC": 8}),
    ("e_mf10_yf11",       "E", "Narrow rsqrt (MF10/YF11)",        {"MANT_FRAC": 10, "Y_FRAC": 11}),

    # ---- X: combinations (Pareto candidates) -------------------------------------
    ("x_lean",            "X", "PWL5 + x>>2 + no gamma",          {"RSQRT_IMPL": 2, "SQ_DROP": 2, "GAMMA_EN": 0}),
    ("x_lean_serial",     "X", "Serial + x>>2 + no gamma",        {"RSQRT_IMPL": 3, "SQ_DROP": 2, "GAMMA_EN": 0}),
    ("x_fast",            "X", "8 lanes, 2 bufs, PWL5",           {"LANES": 8, "NUM_BUFS": 2, "RSQRT_IMPL": 2}),
    ("x_fast_serial",     "X", "8 lanes, 2 bufs, serial",         {"LANES": 8, "NUM_BUFS": 2, "RSQRT_IMPL": 3}),
]

# Focused set used in the paper (precision axis E is left out on purpose).
PAPER = ["base",
         "a_lut6_nr0", "a_lut4_nr1", "a_fisr_nr1", "a_fisr_nr2", "a_pwl5", "a_serial",
         "b_sqdrop2", "b_sqdrop4",
         "c_l2", "c_l4", "c_l8", "c_b2", "c_l2_b2", "c_l4_b2", "c_l8_b2",
         "c_b2_serial", "x_fast", "x_fast_serial",
         "d_nogamma", "d_nogamma_l8", "x_lean"]

# Quick subset that touches every RTL code path (used by verify mode)
VERIFY = ["base", "a_lut6_nr0", "a_lut4_nr2", "a_fisr_nr1", "a_pwl5", "a_serial", "b_sqdrop4",
          "c_l2", "c_l8", "c_b2", "c_l4_b2", "d_nogamma", "e_dw8", "e_mf10_yf11", "x_lean", "x_fast_serial"]


def by_name():
    return {p[0]: p for p in POINTS}
