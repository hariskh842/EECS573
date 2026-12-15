#!/usr/bin/env python3
"""Check the NumPy model (rmsnorm_fixed.py) against the C++ model bit for bit.

  scripts/llm/check_model.py                  # every design point
  scripts/llm/check_model.py --points base,A

For each point it builds model/model_dump.cpp with that configuration
(`make model-dump`), reads the rows and outputs, recomputes them in Python and
compares every output element, rsqrt mantissa and shift.
"""
import argparse
import os
import re
import subprocess
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "experiments"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import design_points as dp  # noqa: E402
import rmsnorm_fixed as rf  # noqa: E402
from run_points import select  # noqa: E402


def check_point(point):
    name, _, _, knobs = point
    args = [f"{k}={v}" for k, v in knobs.items()]
    out = subprocess.run(["make", "-C", ROOT, "--no-print-directory", "show-config"] + args,
                         capture_output=True, text=True).stdout
    bdir = re.search(r"BUILD\s*=\s*(\S+)", out).group(1)
    dump = os.path.join(bdir, "model_dump.txt")
    r = subprocess.run(["make", "-C", ROOT, "--no-print-directory", "model-dump"] + args,
                       capture_output=True, text=True)
    if r.returncode != 0:
        return False, "build/run failed:\n" + r.stdout[-1500:] + r.stderr[-1500:]
    c = rf.Cfg.from_knobs(knobs)
    bad = 0
    n = 0
    for line in open(dump):
        head, xs, gs, ys, tail = line.split("|")
        stride, stat_len, inv_len, eps = map(int, head.split())
        x = np.array(list(map(int, xs.split())), dtype=np.int64)
        g = np.array(list(map(int, gs.split())), dtype=np.int64)
        y_ref = np.array(list(map(int, ys.split())), dtype=np.int64)
        mant_ref, shift_ref = map(int, tail.split())
        y, shifts, mants = rf.rmsnorm_fixed(x, g, inv_len, eps, c, rf.StatCfg(stride, stat_len))
        n += 1
        if not np.array_equal(y[0], y_ref) or mants[0] != mant_ref or shifts[0] != shift_ref:
            bad += 1
    return bad == 0, f"{n} rows, {bad} mismatching"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--points", default="all")
    args = ap.parse_args()
    fails = 0
    for p in select(args.points):
        good, msg = check_point(p)
        fails += not good
        print(f"  {p[0]:<15} {'OK  ' if good else 'FAIL'} {msg}", flush=True)
    print("python model == C++ model" if not fails else f"{fails} point(s) differ")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
