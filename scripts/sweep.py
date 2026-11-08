#!/usr/bin/env python3
"""Run an ablation sweep over Makefile knobs and collect a summary CSV.

Each configuration is built in its own build/<tag>/ directory by the Makefile.
Steps per configuration (select with --steps):
  model : C++ fixed-point model vs float reference (fast, no RTL)
  sim   : Verilator testbench (bit-exact check + accuracy + cycles)
  synth : Yosys area (sky130hd um^2) / logic-depth

Example:
  scripts/sweep.py --steps model,sim --knob NR_ITERS=0,1,2 --knob LUT_ADDR_WIDTH=3,4,6
"""
import argparse
import csv
import itertools
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def make(target, cfg, extra=()):
    args = ["make", "-C", ROOT, target] + [f"{k}={v}" for k, v in cfg.items()] + list(extra)
    return subprocess.run(args, capture_output=True, text=True)


def config_dirs(cfg):
    out = make("show-config", cfg).stdout
    bdir = re.search(r"BUILD\s*=\s*(\S+)", out).group(1)
    sdir = re.search(r"SYN_DIR\s*=\s*(\S+)", out).group(1)
    return bdir, sdir


def read_csv(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return list(csv.DictReader(f))


def summarize_model(bdir):
    rows = read_csv(os.path.join(bdir, "model_sweep.csv"))
    if not rows:
        return {}
    max_e = max(float(r["max_abs_lsb"]) for r in rows)
    n = sum(int(r["n"]) for r in rows)
    mse = sum(float(r["rmse_lsb"]) ** 2 * int(r["n"]) for r in rows) / max(n, 1)
    return {"model_max_abs_lsb": f"{max_e:.4f}", "model_rmse_lsb": f"{mse ** 0.5:.4f}"}


def summarize_sim(bdir, ok):
    rows = read_csv(os.path.join(bdir, "results.csv"))
    res = {"sim_pass": int(ok and rows and all(r["pass"] == "1" for r in rows))}
    big = [r for r in rows if r["test"] == "len_max"]
    if big:
        res["sim_cycles_lenmax"] = big[0]["hw_cycles"]
    return res


def summarize_synth(sdir):
    path = os.path.join(sdir, "stat.txt")
    res = {}
    if os.path.exists(path):
        txt = open(path).read()
        # old Yosys: "Number of cells: N"; new Yosys: "  N  <area> cells"
        cells = re.findall(r"Number of cells:\s+(\d+)", txt) or re.findall(r"^\s*(\d+)\s+[\d.E+-]+\s+cells\s*$", txt, re.M)
        area = re.findall(r"Chip area for (?:top )?module.*?:\s+([\d.]+)", txt)
        if cells:
            res["synth_cells_top"] = cells[-1]
        if area:
            res["synth_area_top"] = area[-1]
    ltp = os.path.join(sdir, "ltp.txt")
    if os.path.exists(ltp):
        m = re.search(r"Longest topological path.*?\(length=(\d+)\)", open(ltp).read())
        if m:
            res["synth_ltp"] = m.group(1)
    return res


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--knob", action="append", default=[], help="NAME=v1,v2,... (Makefile variable)")
    ap.add_argument("--steps", default="model", help="comma list of model,sim,synth")
    ap.add_argument("--out", default=os.path.join(ROOT, "build", "sweep_summary.csv"))
    args = ap.parse_args()

    names, values = [], []
    for k in args.knob:
        name, vals = k.split("=", 1)
        names.append(name)
        values.append(vals.split(","))
    steps = args.steps.split(",")

    results = []
    for combo in itertools.product(*values) if values else [()]:
        cfg = dict(zip(names, combo))
        tag = " ".join(f"{k}={v}" for k, v in cfg.items()) or "(default)"
        print(f"== {tag}", flush=True)
        bdir, sdir = config_dirs(cfg)
        row = dict(cfg)
        if "model" in steps:
            r = make("model", cfg)
            if r.returncode:
                print(r.stdout[-2000:], r.stderr[-2000:], file=sys.stderr)
            row.update(summarize_model(bdir))
        if "sim" in steps:
            r = make("run", cfg)
            if r.returncode:
                print(r.stdout[-2000:], r.stderr[-2000:], file=sys.stderr)
            row.update(summarize_sim(bdir, r.returncode == 0))
        if "synth" in steps:
            r = make("synth", cfg)
            if r.returncode:
                print(r.stdout[-2000:], r.stderr[-2000:], file=sys.stderr)
            row.update(summarize_synth(sdir))
        print("   ", {k: v for k, v in row.items() if k not in cfg}, flush=True)
        results.append(row)

    keys = []
    for r in results:
        keys += [k for k in r if k not in keys]
    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=keys)
        w.writeheader()
        w.writerows(results)
    print(f"summary -> {args.out}")


if __name__ == "__main__":
    main()
