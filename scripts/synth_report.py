#!/usr/bin/env python3
"""Readable summary of a synthesis run (area per module, flops, logic depth,
ABC timing estimate). Also writes <dir>/summary.json for scripts/sweep.py.

  synth_report.py --dir build/<cfg>/synth_sky130hd_10ns --clock-ns 10 [--tag CFG]

Timing note: ABC's `stime` reports the worst combinational delay of each
module's logic (flop output -> flop input / module port) using liberty timing,
a 5 fF load and a buf_1 driver. It is an estimate: no wires, no clock tree,
and paths that cross module boundaries are not joined. Use STA for sign-off
numbers. fmax adds an approximate flop overhead (clk-to-q + setup).
"""
import argparse
import json
import os
import re
import sys

FLOP_OVERHEAD_NS = 0.5  # ~ sky130_fd_sc_hd dfrtp clk->Q + setup at TT, approximate
FLOP_RE = re.compile(r"__(df|edf|sdf|dl)")


# ----------------------------------------------------------------------------- colors
class C:
    on = False

    @staticmethod
    def wrap(code, s):
        return f"\033[{code}m{s}\033[0m" if C.on else s

    bold = staticmethod(lambda s: C.wrap("1", s))
    head = staticmethod(lambda s: C.wrap("1;36", s))
    ok = staticmethod(lambda s: C.wrap("1;32", s))
    bad = staticmethod(lambda s: C.wrap("1;31", s))
    warn = staticmethod(lambda s: C.wrap("1;33", s))
    dim = staticmethod(lambda s: C.wrap("2", s))


def clean_name(n):
    n = n.strip()
    n = re.sub(r"^\$paramod\$[0-9a-f]+\\", "", n)
    n = re.sub(r"^\$paramod\\([^\\]+)\\.*$", r"\1", n)
    return n.lstrip("\\")


# ----------------------------------------------------------------------------- parsing
def parse_stat(path):
    """Return ({module: {cells, area, flops, srams}}, total_area, total_cells)."""
    txt = open(path).read()
    blocks = re.split(r"^=== (.+?) ===\s*$", txt, flags=re.M)
    mods, tot_area, tot_cells = {}, None, None
    for name, body in zip(blocks[1::2], blocks[2::2]):
        if name.strip() == "design hierarchy":
            m = re.search(r"Chip area for top module '[^']*':\s*([\d.]+)", body)
            tot_area = float(m.group(1)) if m else None
            m = re.search(r"Number of cells:\s+(\d+)", body) or re.search(r"^\s*(\d+)\s+\S+\s+cells\s*$", body, re.M)
            tot_cells = int(m.group(1)) if m else None
            continue
        m = re.search(r"Number of cells:\s+(\d+)", body) or re.search(r"^\s*(\d+)\s+\S+\s+cells\s*$", body, re.M)
        cells = int(m.group(1)) if m else 0
        m = re.search(r"Chip area for module '[^']*':\s*([\d.]+)", body)
        area = float(m.group(1)) if m else 0.0
        flops = srams = 0
        for line in body.splitlines():
            # new: "   200  1.2E+03   sky130_fd_sc_hd__dfrtp_1"   old: "  sky130_fd_sc_hd__dfrtp_1   200"
            mm = re.match(r"^\s*(\d+)\s+[\d.E+-]+\s+(\S+)\s*$", line) or re.match(r"^\s*(\d+)\s+(\S+)\s*$", line)
            if mm:
                cnt, cell = int(mm.group(1)), mm.group(2)
            else:
                mm = re.match(r"^\s+(\S+)\s+(\d+)\s*$", line)
                if not mm:
                    continue
                cell, cnt = mm.group(1), int(mm.group(2))
            if cell == "cells":
                continue
            if FLOP_RE.search(cell):
                flops += cnt
            elif "rmsnorm_sram" in cell:
                srams += cnt
        mods[clean_name(name)] = {"cells": cells, "area": area, "flops": flops, "srams": srams}
    if tot_area is None:
        tot_area = sum(m["area"] for m in mods.values())
    if tot_cells is None:
        tot_cells = sum(m["cells"] for m in mods.values())
    return mods, tot_area, tot_cells


def parse_abc_delays(log_path):
    """Worst ABC `stime` delay (ns) per module from yosys.log."""
    delays, cur = {}, None
    if not os.path.exists(log_path):
        return delays
    for line in open(log_path, errors="replace"):
        m = re.search(r"Extracting gate netlist of module `([^']+)'", line)
        if m:
            cur = clean_name(m.group(1))
            continue
        m = re.search(r"Delay\s*=\s*([\d.]+)\s*ps", line)
        if m and cur:
            delays[cur] = float(m.group(1)) / 1000.0  # last value = final stime
    return delays


def parse_sta(d):
    """sta_summary.txt (+ total power from sta_power.rpt), or {} if STA was not run."""
    path = os.path.join(d, "sta_summary.txt")
    if not os.path.exists(path):
        return {}
    out = {}
    for line in open(path):
        k, _, v = line.partition(" ")
        try:
            out[k] = float(v)
        except ValueError:
            pass
    rpt = os.path.join(d, "sta_power.rpt")
    if os.path.exists(rpt):
        for line in open(rpt):
            if line.strip().startswith("Total"):
                nums = re.findall(r"[-+]?\d*\.?\d+(?:[eE][-+]?\d+)?", line)
                if len(nums) >= 4:
                    out["power_w"] = float(nums[3])   # internal, switching, leakage, total
                break
    return out


def parse_ltp(path):
    if not os.path.exists(path):
        return None
    m = re.search(r"Longest topological path in \S+ \(length=(\d+)\)", open(path).read())
    return int(m.group(1)) if m else None


# ----------------------------------------------------------------------------- report
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dir", required=True)
    ap.add_argument("--clock-ns", type=float, default=0.0)
    ap.add_argument("--tag", default="")
    ap.add_argument("--lib", default="")
    ap.add_argument("--color", choices=["auto", "always", "never"], default="auto")
    ap.add_argument("--sta", action="store_true", help="also report OpenSTA results (make sta)")
    args = ap.parse_args()

    C.on = args.color == "always" or (args.color == "auto" and sys.stdout.isatty() and not os.environ.get("NO_COLOR"))

    stat = os.path.join(args.dir, "stat.txt")
    if not os.path.exists(stat) or os.path.getsize(stat) == 0:
        print(C.bad(f"No synthesis results in {args.dir}") + " - run 'make synth' (see yosys.log if it failed)")
        return 1

    mods, tot_area, tot_cells = parse_stat(stat)
    delays = parse_abc_delays(os.path.join(args.dir, "yosys.log"))
    depth = parse_ltp(os.path.join(args.dir, "ltp.txt"))
    tot_flops = sum(m["flops"] for m in mods.values())
    tot_srams = sum(m["srams"] for m in mods.values())

    W = 78
    print()
    print(C.head("=" * W))
    title = "SYNTHESIS REPORT" + (f"  {args.lib}" if args.lib else "")
    print(C.head(title))
    if args.tag:
        print(C.dim(f"config : {args.tag}"))
    print(C.dim(f"results: {args.dir}"))
    print(C.head("-" * W))

    hdr = f"{'module':<20}{'cells':>8}{'flops':>8}{'area (um^2)':>14}{'share':>8}{'comb delay':>14}"
    print(C.bold(hdr))
    order = sorted(mods.items(), key=lambda kv: -kv[1]["area"])
    worst_mod, worst = None, 0.0
    for name, m in order:
        share = 100.0 * m["area"] / tot_area if tot_area else 0.0
        d = delays.get(name)
        if d is not None and d > worst:
            worst, worst_mod = d, name
        dstr = f"{d:.2f} ns" if d is not None else "-"
        bar = "#" * int(round(share / 5))
        print(f"{name:<20}{m['cells']:>8,}{m['flops']:>8,}{m['area']:>14,.1f}{share:>7.1f}%{dstr:>14}  {C.dim(bar)}")
    print(C.head("-" * W))
    print(C.bold(f"{'TOTAL':<20}{tot_cells:>8,}{tot_flops:>8,}{tot_area:>14,.1f}") +
          f"   = {C.ok(f'{tot_area / 1e6:.4f} mm^2')}")
    if tot_srams:
        print(C.warn(f"note: {tot_srams} SRAM instance(s) black-boxed - memory area NOT included"))

    print(C.head("-" * W))
    print(C.bold("timing (estimate)"))
    if depth is not None:
        print(f"  logic depth (reg-to-reg) : {depth} cells")
    summary = {"area_um2": tot_area, "cells": tot_cells, "flops": tot_flops, "ltp": depth,
               "crit_comb_ns": None, "fmax_mhz": None, "slack_ns": None, "crit_module": None}
    if worst_mod:
        period = worst + FLOP_OVERHEAD_NS
        fmax = 1000.0 / period
        summary.update(crit_comb_ns=worst, fmax_mhz=fmax, crit_module=worst_mod)
        print(f"  worst comb delay (ABC)   : {worst:.2f} ns  in {worst_mod}")
        print(f"  est. min period / fmax   : {period:.2f} ns  ->  " + C.bold(f"{fmax:.0f} MHz") +
              C.dim(f"   (+{FLOP_OVERHEAD_NS} ns flop overhead)"))
        if args.clock_ns > 0:
            slack = args.clock_ns - period
            summary["slack_ns"] = slack
            s = f"{slack:+.2f} ns vs {args.clock_ns:g} ns target"
            print(f"  est. slack               : " + (C.ok(s + "  MET") if slack >= 0 else C.bad(s + "  VIOLATED")))
    else:
        print(C.warn("  no ABC delay found in yosys.log (generic-gate run or older Yosys)"))
    print(C.dim("  ABC estimate per module: no wires/clock tree; use STA for sign-off"))
    sta = parse_sta(args.dir)
    if sta:
        print(C.head("-" * W))
        print(C.bold("static timing / power (OpenSTA)"))
        wns = sta.get("wns_ns")
        if wns is not None and sta.get("period_ns"):
            if sta.get("fmax_mhz"):          # bisection result from sta.tcl
                fmax = sta["fmax_mhz"]
            else:
                fmax = 1000.0 / (sta["period_ns"] - wns) if sta["period_ns"] - wns > 0 else None
            s = f"WNS {wns:+.3f} ns at {sta['period_ns']:g} ns"
            print("  " + (C.ok(s + "  MET") if wns >= 0 else C.bad(s + "  VIOLATED")))
            if fmax:
                lim = "  (SRAM-limited)" if sta.get("sram_limited") else ""
                print(f"  fmax (setup)             : " + C.bold(f"{fmax:.0f} MHz") + lim)
                summary["sta_fmax_mhz"] = fmax
            summary["sta_wns_ns"] = wns
        if sta.get("power_w") is not None:
            pw = sta["power_w"]
            print(f"  total power (activity {sta.get('activity', '?')}): {pw * 1e3:.3f} mW")
            summary["sta_power_w"] = pw
    print(C.head("=" * W))

    with open(os.path.join(args.dir, "summary.json"), "w") as f:
        json.dump({"modules": mods, **summary}, f, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
