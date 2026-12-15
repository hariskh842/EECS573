#!/usr/bin/env python3
"""Print the headline numbers of the ablation study from the results tables.

  scripts/summarize_results.py                       # results/points.csv + results/points_speed.csv
  scripts/summarize_results.py --area A.csv --speed B.csv

Inputs (written by scripts/run_points.py):
  results/points.csv        area-driven synthesis: area, cycles, accuracy
  results/points_speed.csv  timing-driven synthesis (--goal speed): clock and energy

Only the Python standard library is needed. Missing columns or files are shown as "--".
"""
import argparse
import csv
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
N = 1024


def read(path):
    if not os.path.exists(path):
        return {}
    with open(path, newline="") as f:
        return {r["name"]: r for r in csv.DictReader(f)}


def num(row, key):
    try:
        v = row.get(key, "")
        return float(v) if v not in ("", None) else None
    except (TypeError, ValueError):
        return None


def fmt(v, spec):
    return "--" if v is None else format(v, spec)


def ratio(a, b):
    return None if a is None or b in (None, 0) else a / b


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--area", default=os.path.join(ROOT, "results", "points.csv"))
    ap.add_argument("--speed", default=os.path.join(ROOT, "results", "points_speed.csv"))
    args = ap.parse_args()
    area, speed = read(args.area), read(args.speed)
    if not area:
        sys.exit(f"no results in {args.area}: run scripts/run_points.py --points paper first")

    names = list(area)
    print(f"Design points (N = {N}). Area/cycles/SNR: {os.path.relpath(args.area, ROOT)}; "
          f"fmax/energy: {os.path.relpath(args.speed, ROOT) if speed else 'not available'}\n")
    hdr = f"{'design':<15}{'logic':>8}{'SRAM':>8}{'total':>8}{'cyc/row':>9}{'el/cyc':>8}" \
          f"{'SNR dB':>8}{'fmax':>7}{'pJ/el':>7}"
    print(hdr)
    print(f"{'':<15}{'kum2':>8}{'kum2':>8}{'mm2':>8}{'':>9}{'':>8}{'gauss':>8}{'MHz':>7}{'':>7}")
    print("-" * len(hdr))
    for n in names:
        a, s = area[n], speed.get(n, {})
        print(f"{n:<15}"
              f"{fmt(ratio(num(a, 'area_um2'), 1e3), '8.1f')}"
              f"{fmt(ratio(num(a, 'sram_area_um2'), 1e3), '8.0f')}"
              f"{fmt(ratio(num(a, 'total_area_um2'), 1e6), '8.3f')}"
              f"{fmt(num(a, f'steady_cpr_n{N}'), '9.0f')}"
              f"{fmt(num(a, f'elem_per_cycle_n{N}'), '8.2f')}"
              f"{fmt(num(a, 'e2e_snr_db_gauss'), '8.1f')}"
              f"{fmt(num(s, 'ppa_fmax_mhz'), '7.0f')}"
              f"{fmt(num(s, f'energy_pj_elem_n{N}'), '7.0f')}")

    b = area.get("base", {})
    bs = speed.get("base", {})

    def tot(n):
        return num(area.get(n, {}), "total_area_um2")

    def epc(n):
        return num(area.get(n, {}), f"elem_per_cycle_n{N}")

    def pct(x):
        return None if x is None else 100 * x

    a_pts = [n for n in names if n.startswith("a_")]
    a_delta = max((abs(ratio(tot(n), tot("base")) - 1) for n in a_pts if tot(n)), default=None)
    fmax = [num(speed[n], "ppa_fmax_mhz") for n in speed if num(speed[n], "ppa_fmax_mhz")]
    sweep = os.path.join(ROOT, "results", "base", "model_sweep.csv")
    half = {}
    if os.path.exists(sweep):
        with open(sweep, newline="") as f:
            for r in csv.DictReader(f):
                if r["len"] == str(N) and r["stat_stride_log2"] == "1":
                    half[r["dist"]] = float(r["e2e_snr_db"])

    print("\nHeadline results")
    lines = [
        ("SRAM share of baseline area", fmt(pct(ratio(num(b, "sram_area_um2"), tot("base"))), ".1f") + " %"),
        ("Largest total-area change from any 1/sqrt engine (axis A)", fmt(pct(a_delta), ".1f") + " %"),
        ("Total area change from gamma folding (d_nogamma)", fmt(pct(ratio(tot("d_nogamma"), tot("base")) - 1
                                                                    if tot("d_nogamma") else None), "+.1f") + " %"),
        ("Baseline SNR (Gaussian rows)", fmt(num(b, "e2e_snr_db_gauss"), ".1f") + " dB"),
        ("SNR with half-row statistics, Gaussian / outlier rows",
         f"{fmt(half.get('gauss'), '.1f')} / {fmt(half.get('outlier'), '.1f')} dB"),
        ("8 lanes: throughput x / area x",
         f"{fmt(ratio(epc('c_l8'), epc('base')), '.2f')} / {fmt(ratio(tot('c_l8'), tot('base')), '.2f')}"),
        ("2 buffers: throughput x / area x",
         f"{fmt(ratio(epc('c_b2'), epc('base')), '.2f')} / {fmt(ratio(tot('c_b2'), tot('base')), '.2f')}"),
        ("8 lanes + 2 buffers: throughput x / area x",
         f"{fmt(ratio(epc('c_l8_b2'), epc('base')), '.2f')} / {fmt(ratio(tot('c_l8_b2'), tot('base')), '.2f')}"),
        ("Clock range over all designs (timing-driven)",
         f"{fmt(min(fmax) if fmax else None, '.1f')} - {fmt(max(fmax) if fmax else None, '.1f')} MHz"),
        ("Baseline energy per element -> 8 lanes + 2 buffers",
         f"{fmt(num(bs, f'energy_pj_elem_n{N}'), '.1f')} -> "
         f"{fmt(num(speed.get('c_l8_b2', {}), f'energy_pj_elem_n{N}'), '.1f')} pJ"),
    ]
    w = max(len(k) for k, _ in lines)
    for k, v in lines:
        print(f"  {k:<{w}}  {v}")


if __name__ == "__main__":
    main()
