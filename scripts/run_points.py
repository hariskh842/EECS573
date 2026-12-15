#!/usr/bin/env python3
"""Run the ablation design points and collect one summary row per point.

  scripts/run_points.py --verify                   # lint + quick sim of a covering subset
  scripts/run_points.py                            # everything: lint, sim, synth, model
  scripts/run_points.py --points A,c_l8 --steps synth,model --jobs 4
  scripts/run_points.py --steps synth,ppa        # + timing/power (scripts/ppa.py, no OpenSTA)
  scripts/run_points.py --goal speed             # timing-driven synthesis (Booth + Kogge-Stone,
                                                 # 5 ns target) -> results/points_speed.csv

Points are defined in experiments/design_points.py ("all", "paper", "verify",
axis letters A-E/X, or point names, comma separated).

Outputs
  results/points.csv            one row per point (the paper's master table); separate runs
                                merge into it per point (use --fresh to start over)
  results/<point>/              per-point artefacts (sim results, model CSVs, synth summary)
  results/logs/<point>_<step>.log
"""
import argparse
import concurrent.futures as cf
import csv
import json
import os
import re
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "experiments"))
import area_model  # noqa: E402
import design_points as dp  # noqa: E402

RESULTS = os.path.join(ROOT, "results")
LOGS = os.path.join(RESULTS, "logs")


# ----------------------------------------------------------------------------- terminal
class C:
    on = sys.stdout.isatty() and not os.environ.get("NO_COLOR")

    @staticmethod
    def w(code, s):
        return f"\033[{code}m{s}\033[0m" if C.on else s


ok = lambda s: C.w("1;32", s)
bad = lambda s: C.w("1;31", s)
head = lambda s: C.w("1;36", s)
dim = lambda s: C.w("2", s)


# ----------------------------------------------------------------------------- helpers
def knob_args(knobs):
    return [f"{k}={v}" for k, v in knobs.items()]


def make(target, knobs, log_path, extra=()):
    cmd = ["make", "-C", ROOT, "--no-print-directory", target] + knob_args(knobs) + list(extra)
    env = dict(os.environ, NO_COLOR="1")
    t0 = time.time()
    with open(log_path, "w") as log:
        log.write("$ " + " ".join(cmd) + "\n")
        log.flush()
        rc = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, env=env).returncode
    return rc, time.time() - t0


def config_dirs(knobs):
    out = subprocess.run(["make", "-C", ROOT, "--no-print-directory", "show-config"] + knob_args(knobs),
                         capture_output=True, text=True).stdout
    bdir = re.search(r"BUILD\s*=\s*(\S+)", out).group(1)
    sdir = re.search(r"SYN_DIR\s*=\s*(\S+)", out).group(1)
    return bdir, sdir


def read_csv(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return list(csv.DictReader(f))


def copy_if(src, dst_dir, name=None):
    if os.path.exists(src):
        shutil.copy(src, os.path.join(dst_dir, name or os.path.basename(src)))


# ----------------------------------------------------------------------------- steps
def step_lint(name, knobs, row, _bdir, _sdir):
    rc, _ = make("lint", knobs, os.path.join(LOGS, f"{name}_lint.log"))
    row["lint"] = "PASS" if rc == 0 else "FAIL"
    return rc == 0


def step_sim(name, knobs, row, bdir, _sdir, quick=False):
    extra = ["RUN_ARGS=--quick"] if quick else []
    log = os.path.join(LOGS, f"{name}_sim.log")
    rc, secs = make("run", knobs, log, extra)
    text = open(log, errors="replace").read()
    passed = rc == 0 and "TEST PASSED" in text
    row["sim"] = "PASS" if passed else "FAIL"
    m = re.search(r"(\d+) checks, (\d+) failures", text)
    if m:
        row["sim_checks"], row["sim_failures"] = int(m.group(1)), int(m.group(2))
    rows = read_csv(os.path.join(bdir, "results.csv"))
    for r in rows:
        if r["test"].startswith("bench_summary_n"):
            n = r["len"]
            row[f"latency_n{n}"] = int(r["hw_cycles"])
            row[f"steady_cpr_n{n}"] = float(r["steady_cycles_per_row"])
            row[f"elem_per_cycle_n{n}"] = round(int(n) / float(r["steady_cycles_per_row"]), 4)
    dst = os.path.join(RESULTS, name)
    copy_if(os.path.join(bdir, "results.csv"), dst, "sim_results.csv")
    copy_if(os.path.join(bdir, "sim.log"), dst)
    row["sim_secs"] = round(secs, 1)
    return passed


def step_synth(name, knobs, row, _bdir, sdir):
    rc, secs = make("synth", knobs, os.path.join(LOGS, f"{name}_synth.log"))
    row["synth"] = "PASS" if rc == 0 else "FAIL"
    row["synth_secs"] = round(secs, 1)
    path = os.path.join(sdir, "summary.json")
    if rc == 0 and os.path.exists(path):
        d = json.load(open(path))
        row["area_um2"] = round(d["area_um2"], 1)
        row["total_area_um2"] = round(d["area_um2"] + row["sram_area_um2"], 1)
        row["cells"] = d["cells"]
        row["flops"] = d["flops"]
        row["ltp_cells"] = d.get("ltp")
        if d.get("crit_comb_ns") is not None:
            row["crit_ns"] = round(d["crit_comb_ns"], 3)
            row["fmax_mhz"] = round(d["fmax_mhz"], 1)
            row["crit_module"] = d["crit_module"]
        for mod, m in d.get("modules", {}).items():
            row[f"area_{mod}"] = round(m["area"], 1)
        copy_if(path, os.path.join(RESULTS, name), "synth_summary.json")
        copy_if(os.path.join(sdir, "stat.txt"), os.path.join(RESULTS, name), "synth_stat.txt")
    return rc == 0


def step_sta(name, knobs, row, _bdir, sdir):
    rc, _ = make("sta", knobs, os.path.join(LOGS, f"{name}_sta.log"))
    row["sta"] = "PASS" if rc == 0 else "FAIL"
    path = os.path.join(sdir, "summary.json")
    if rc == 0 and os.path.exists(path):
        d = json.load(open(path))
        for k in ("sta_fmax_mhz", "sta_wns_ns", "sta_power_w"):
            if d.get(k) is not None:
                row[k] = round(d[k], 6)
        for f in ("sta_timing.rpt", "sta_power.rpt"):
            copy_if(os.path.join(sdir, f), os.path.join(RESULTS, name))
    return rc == 0


def step_ppa(name, knobs, row, _bdir, sdir):
    rc, _ = make("ppa", knobs, os.path.join(LOGS, f"{name}_ppa.log"))
    row["ppa"] = "PASS" if rc == 0 else "FAIL"
    path = os.path.join(sdir, "ppa.json")
    if rc == 0 and os.path.exists(path):
        d = json.load(open(path))
        row["ppa_fmax_mhz"] = round(d["fmax_mhz"], 2)
        row["ppa_period_ns"] = round(d["min_period_ns"], 4)
        row["ppa_sram_limited"] = int(d["sram_limited"])
        row["ppa_edyn_pj_cycle"] = round(d["energy_dyn_pj_per_cycle"], 3)
        row["ppa_eclk_pj_cycle"] = round(d.get("energy_clk_pj_per_cycle", 0.0), 3)
        row["ppa_power_mw"] = round(d["power_mw"], 4)          # at PPA_FREQ_MHZ
        row["ppa_power_freq_mhz"] = d["freq_mhz"]
        row["ppa_leak_uw"] = round(d["leakage_uw"], 4)
        row["ppa_activity"] = d["activity"]
        blocks = d.get("period_by_block_ns", {})
        rs = [v for k, v in blocks.items() if "u_rsqrt" in k]
        if rs:
            row["ppa_rsqrt_period_ns"] = max(rs)
        cp = d.get("critical_path") or {}
        ep = cp.get("endpoint", "")
        row["ppa_crit_endpoint"] = ep
        copy_if(os.path.join(sdir, "ppa_timing.rpt"), os.path.join(RESULTS, name))
    return rc == 0


def add_derived(r):
    """Throughput / energy / efficiency metrics from cycles + timing + power."""
    def f(k):
        try:
            return float(r[k])
        except (KeyError, TypeError, ValueError):
            return None
    fmax, edyn = f("ppa_fmax_mhz"), f("ppa_edyn_pj_cycle")
    tot, logic = f("total_area_um2"), f("area_um2")
    for n in ("64", "1024"):
        epc = f(f"elem_per_cycle_n{n}")
        if epc and fmax:
            thr = epc * fmax                                   # Melem/s
            r[f"thr_melem_s_n{n}"] = round(thr, 2)
            if tot:
                r[f"thr_per_mm2_n{n}"] = round(thr / (tot * 1e-6), 2)
            if logic:
                r[f"thr_per_logic_mm2_n{n}"] = round(thr / (logic * 1e-6), 2)
        if epc and edyn:
            r[f"energy_pj_elem_n{n}"] = round(edyn / epc, 3)   # logic dynamic energy per element
    return r


def step_model(name, knobs, row, bdir, _sdir):
    log = os.path.join(LOGS, f"{name}_model.log")
    rc, _ = make("model", knobs, log)
    text = open(log, errors="replace").read()
    m = re.search(r"rsqrt engine \S+: max \|rel err\| ([\d.eE+-]+) \(([\d.]+) bits\)", text)
    if m:
        row["rsqrt_max_rel_err"] = float(m.group(1))
        row["rsqrt_bits"] = float(m.group(2))
    for r in read_csv(os.path.join(bdir, "model_sweep.csv")):
        if r["len"] == "1024" and r["stat_stride_log2"] == "0" and float(r["stat_frac"]) == 1.0:
            d = r["dist"]
            row[f"rmse_lsb_{d}"] = round(float(r["rmse_lsb"]), 4)
            row[f"maxerr_lsb_{d}"] = round(float(r["max_abs_lsb"]), 3)
            row[f"snr_db_{d}"] = round(float(r["snr_db"]), 2)
            row[f"e2e_snr_db_{d}"] = round(float(r["e2e_snr_db"]), 2)
    dst = os.path.join(RESULTS, name)
    copy_if(os.path.join(bdir, "model_sweep.csv"), dst)
    copy_if(os.path.join(bdir, "rsqrt_curve.csv"), dst)
    row["model"] = "PASS" if rc == 0 else "FAIL"
    return rc == 0


# ----------------------------------------------------------------------------- driver
def run_point(point, steps, quick):
    name, axis, label, knobs = point
    os.makedirs(os.path.join(RESULTS, name), exist_ok=True)
    bdir, sdir = config_dirs(knobs)
    row = {"name": name, "axis": axis, "label": label,
           "knobs": " ".join(f"{k}={v}" for k, v in knobs.items()) or "(baseline)"}
    row.update(area_model.memory(knobs))          # analytic SRAM area (memories are black boxes)
    good = True
    if "lint" in steps:
        good &= step_lint(name, knobs, row, bdir, sdir)
    if "sim" in steps and good:
        good &= step_sim(name, knobs, row, bdir, sdir, quick)
    if "synth" in steps and (good or "sim" not in steps):
        step_synth(name, knobs, row, bdir, sdir)
    have_netlist = os.path.exists(os.path.join(sdir, "netlist.v"))
    if "sta" in steps and (row.get("synth") == "PASS" or ("synth" not in steps and have_netlist)):
        step_sta(name, knobs, row, bdir, sdir)
    have_netlist = os.path.exists(os.path.join(sdir, "netlist.v"))
    if "ppa" in steps and (row.get("synth") == "PASS" or ("synth" not in steps and have_netlist)):
        step_ppa(name, knobs, row, bdir, sdir)
    if "model" in steps:
        step_model(name, knobs, row, bdir, sdir)
    return row


def select(spec):
    pts = dp.by_name()
    out = []
    for tok in spec.split(","):
        tok = tok.strip()
        if tok == "all":
            out += dp.POINTS
        elif tok == "verify":
            out += [pts[n] for n in dp.VERIFY]
        elif tok == "paper":
            out += [pts[n] for n in dp.PAPER]
        elif len(tok) == 1 and tok.isalpha():
            out += [p for p in dp.POINTS if p[1] == tok.upper()]
        elif tok in pts:
            out.append(pts[tok])
        else:
            raise SystemExit(f"unknown design point or axis: {tok}")
    seen, uniq = set(), []
    for p in out:
        if p[0] not in seen:
            seen.add(p[0])
            uniq.append(p)
    return uniq


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--points", default="all")
    ap.add_argument("--steps", default="lint,sim,synth,model")
    ap.add_argument("--jobs", type=int, default=1, help="design points run in parallel")
    ap.add_argument("--quick", action="store_true", help="short simulation (RUN_ARGS=--quick)")
    ap.add_argument("--verify", action="store_true", help="= --points verify --steps lint,sim --quick")
    ap.add_argument("--out", default=os.path.join(RESULTS, "points.csv"))
    ap.add_argument("--fresh", action="store_true", help="overwrite the output table instead of merging")
    ap.add_argument("--goal", choices=("area", "speed"), default=None,
                    help="synthesis goal (SYN_GOAL); speed defaults to a 5 ns target and "
                         "results/points_speed.csv")
    ap.add_argument("--clock-ns", type=float, default=None, help="synthesis delay target (CLK_PERIOD_NS)")
    args = ap.parse_args()
    if args.goal:
        os.environ["SYN_GOAL"] = args.goal
    if args.goal == "speed" and args.clock_ns is None:
        args.clock_ns = 5
    if args.clock_ns is not None:
        os.environ["CLK_PERIOD_NS"] = f"{args.clock_ns:g}"
    if args.goal == "speed" and args.out == os.path.join(RESULTS, "points.csv"):
        args.out = os.path.join(RESULTS, "points_speed.csv")
    if args.verify:
        args.points, args.steps, args.quick = "verify", "lint,sim", True
        if args.out == os.path.join(RESULTS, "points.csv"):
            args.out = os.path.join(RESULTS, "verify.csv")

    points = select(args.points)
    steps = [s.strip() for s in args.steps.split(",")]
    os.makedirs(LOGS, exist_ok=True)
    # Generate every point's LUT/PWL tables serially first (avoids races in make).
    for p in points:
        subprocess.run(["make", "-C", ROOT, "--no-print-directory", "lut"] + knob_args(p[3]),
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    print(head(f"== {len(points)} design point(s), steps: {','.join(steps)}, jobs: {args.jobs}"))
    rows = []
    t0 = time.time()
    with cf.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        futs = {ex.submit(run_point, p, steps, args.quick): p for p in points}
        for fut in cf.as_completed(futs):
            row = fut.result()
            rows.append(row)
            status = []
            for s in ("lint", "sim", "synth", "sta", "ppa", "model"):
                if s in row:
                    status.append(f"{s}:" + (ok(row[s]) if row[s] == "PASS" else bad(row[s])))
            extra = []
            if "area_um2" in row:
                extra.append(f"area={row['area_um2']:.0f}um2")
            if "fmax_mhz" in row:
                extra.append(f"fmax~{row['fmax_mhz']:.0f}MHz")
            if "sta_fmax_mhz" in row:
                extra.append(f"fmax(STA)={row['sta_fmax_mhz']:.0f}MHz")
            if "ppa_fmax_mhz" in row:
                extra.append(f"fmax(ppa)={row['ppa_fmax_mhz']:.0f}MHz power@{row.get('ppa_power_freq_mhz', 100):g}MHz="
                             f"{row.get('ppa_power_mw', 0):.2f}mW")
            if "steady_cpr_n1024" in row:
                extra.append(f"cyc/row(1024)={row['steady_cpr_n1024']:.0f}")
            if "e2e_snr_db_gauss" in row:
                extra.append(f"SNR={row['e2e_snr_db_gauss']:.1f}dB")
            print(f"  {row['name']:<15} {' '.join(status)}  {dim(' '.join(extra))}", flush=True)

    # Merge into an existing table so separate runs (e.g. model now, synth later)
    # accumulate columns per design point instead of overwriting each other.
    merged = {}
    if os.path.exists(args.out) and not args.fresh:
        with open(args.out) as f:
            for r in csv.DictReader(f):
                merged[r["name"]] = {k: v for k, v in r.items() if v not in ("", None)}
    for r in rows:
        merged.setdefault(r["name"], {}).update(r)
    for r in merged.values():
        add_derived(r)
    order = {p[0]: i for i, p in enumerate(dp.POINTS)}
    rows_out = sorted(merged.values(), key=lambda r: order.get(r["name"], 999))
    keys = []
    for r in rows_out:
        keys += [k for k in r if k not in keys]
    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=keys)
        w.writeheader()
        w.writerows(rows_out)

    fails = [r["name"] for r in rows if any(r.get(s) == "FAIL" for s in ("lint", "sim", "synth", "sta", "ppa", "model"))]
    print(head(f"== done in {time.time() - t0:.0f}s -> {args.out}"))
    if fails:
        print(bad(f"FAILED: {', '.join(fails)}  (logs in {LOGS})"))
        return 1
    print(ok("ALL PASSED"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
