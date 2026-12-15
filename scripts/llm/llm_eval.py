#!/usr/bin/env python3
"""LLM experiments: real RMSNorm activations and perplexity impact.

Model: Qwen2.5-0.5B (hidden size 896, RMSNorm) by default; any Hugging Face
causal LM whose norm layers are *RMSNorm modules works.

Subcommands
  activations   dump real RMSNorm inputs + weights        (needs torch, transformers)
                -> results/llm/activations.npz, results/llm/act_stats.csv
  act-error     run the dumped activations through every design point (NumPy only)
                -> results/llm/act_error.csv
  ppl           perplexity with every RMSNorm replaced by the bit-exact model
                -> results/llm/points_ppl.csv            (needs torch, transformers)
  ppl-stats     perplexity for the statistics shortcuts (strided / prefix subsets)
                -> results/llm/stats_ppl.csv             (needs torch, transformers)

  pip install torch transformers datasets numpy
  python3 scripts/llm/llm_eval.py activations
  python3 scripts/llm/llm_eval.py act-error --points all
  python3 scripts/llm/llm_eval.py ppl --points base,A,D,E,X --max-chunks 20
  python3 scripts/llm/llm_eval.py ppl-stats --max-chunks 20

Hardware formats for the LLM experiments: real activations need a wider output
and gamma range than the defaults (outlier channels normalise to |y| >> 32 and
some norm weights exceed 8), so every point is evaluated with the overrides in
--llm-overrides (default: GAMMA_FRAC=10 OUT_WIDTH=24 OUT_FRAC=12). Each row is
scaled by a power of two on the host to fill the input width (RMSNorm is scale
invariant; eps is scaled to match). Output/gamma saturation is reported.
"""
import argparse
import csv
import math
import os
import sys
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "experiments"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import rmsnorm_fixed as rf  # noqa: E402
from run_points import select  # noqa: E402

OUT_DIR = os.path.join(ROOT, "results", "llm")


def parse_overrides(s):
    out = {}
    for tok in (s or "").split():
        k, v = tok.split("=", 1)
        out[k] = v
    return out


def point_cfg(point, overrides):
    return rf.Cfg.from_knobs(point[3], **overrides)


def write_csv(path, rows):
    if not rows:
        return
    keys = []
    for r in rows:
        keys += [k for k in r if k not in keys]
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=keys)
        w.writeheader()
        w.writerows(rows)
    print(f"-> {path}")


def snr_db(ref, got):
    err = np.sum((got - ref) ** 2)
    sig = np.sum(ref ** 2)
    return float("inf") if err == 0 else 10.0 * math.log10(sig / err)


# ---------------------------------------------------------------------------- torch helpers
def load_model(name, device):
    import torch
    from transformers import AutoModelForCausalLM, AutoTokenizer
    tok = AutoTokenizer.from_pretrained(name)
    model = AutoModelForCausalLM.from_pretrained(name, torch_dtype=torch.float32)
    model.to(device).eval()
    return model, tok


def pick_device(req):
    import torch
    if req != "auto":
        return req
    if torch.cuda.is_available():
        return "cuda"
    if getattr(torch.backends, "mps", None) and torch.backends.mps.is_available():
        return "mps"
    return "cpu"


def norm_modules(model):
    """All RMSNorm layers, as (name, module, eps)."""
    out = []
    for name, mod in model.named_modules():
        if type(mod).__name__.endswith("RMSNorm") and hasattr(mod, "weight"):
            eps = getattr(mod, "variance_epsilon", getattr(mod, "eps", 1e-6))
            out.append((name, mod, float(eps)))
    if not out:
        raise SystemExit("no *RMSNorm modules found in this model")
    return out


def load_text(args):
    if args.text_file:
        return open(args.text_file).read()
    try:
        from datasets import load_dataset
        ds = load_dataset("wikitext", "wikitext-2-raw-v1", split="test")
        return "\n\n".join(ds["text"])
    except Exception as ex:  # noqa: BLE001
        raise SystemExit(f"could not load wikitext-2 ({ex}); pass --text-file") from ex


def token_chunks(tok, text, seq_len, max_chunks):
    ids = tok(text, return_tensors="pt").input_ids[0]
    n = min(max_chunks, ids.numel() // seq_len)
    return [ids[i * seq_len:(i + 1) * seq_len] for i in range(n)]


def perplexity(model, chunks, device):
    import torch
    nll = 0.0
    with torch.no_grad():
        for c in chunks:
            ids = c.unsqueeze(0).to(device)
            nll += float(model(ids, labels=ids).loss)
    return math.exp(nll / len(chunks))


class NormPatch:
    """Replace every RMSNorm forward with the bit-exact hardware model."""

    def __init__(self, norms, cfg, stat=None, mode="hw"):
        self.norms, self.cfg, self.stat, self.mode = norms, cfg, stat, mode
        self.saved = []
        self.out_sat, self.gamma_sat, self.calls = 0.0, 0.0, 0

    def __enter__(self):
        import torch
        for _, mod, eps in self.norms:
            self.saved.append((mod, mod.forward))
            w = mod.weight.detach().double().cpu().numpy()

            def fwd(hidden, _w=w, _eps=eps):
                shape, dtype, device = hidden.shape, hidden.dtype, hidden.device
                x = hidden.detach().double().cpu().numpy().reshape(-1, shape[-1])
                if self.mode == "float":
                    y = rf.rmsnorm_float_rows(x, _w, _eps)
                else:
                    y, info = rf.rmsnorm_emulate(x, _w, _eps, self.cfg, self.stat)
                    self.out_sat += info["out_sat_frac"]
                    self.gamma_sat += info["gamma_sat_frac"]
                    self.calls += 1
                return torch.from_numpy(y.reshape(shape)).to(device=device, dtype=dtype)

            mod.forward = fwd
        return self

    def __exit__(self, *exc):
        for mod, f in self.saved:
            mod.forward = f
        return False


# ---------------------------------------------------------------------------- subcommands
def cmd_activations(args):
    import torch
    device = pick_device(args.device)
    model, tok = load_model(args.model, device)
    norms = norm_modules(model)
    chunks = token_chunks(tok, load_text(args), args.seq_len, args.max_chunks)
    captured = {name: [] for name, _, _ in norms}
    hooks = []
    for name, mod, _ in norms:
        def hook(_m, inp, _name=name):
            x = inp[0].detach().float().cpu().numpy().reshape(-1, inp[0].shape[-1])
            captured[_name].append(x)
        hooks.append(mod.register_forward_pre_hook(hook))
    with torch.no_grad():
        for c in chunks:
            model(c.unsqueeze(0).to(device))
    for h in hooks:
        h.remove()
    rng = np.random.default_rng(args.seed)
    arrays, stats = {}, []
    for i, (name, mod, eps) in enumerate(norms):
        x = np.concatenate(captured[name], axis=0)
        sel = rng.choice(x.shape[0], size=min(args.rows_per_layer, x.shape[0]), replace=False)
        arrays[f"x_{i}"] = x[sel].astype(np.float32)
        arrays[f"w_{i}"] = mod.weight.detach().float().cpu().numpy()
        arrays[f"eps_{i}"] = np.array(eps)
        rms = np.sqrt(np.mean(x.astype(np.float64) ** 2, axis=1))
        crest = np.max(np.abs(x), axis=1) / np.maximum(rms, 1e-30)
        chan = np.argmax(np.mean(np.abs(x), axis=0))
        z = (x - x.mean()) / (x.std() + 1e-30)
        stats.append({"layer": i, "name": name, "rows": x.shape[0], "hidden": x.shape[1],
                      "rms_median": float(np.median(rms)), "max_abs": float(np.max(np.abs(x))),
                      "crest_median": float(np.median(crest)), "crest_max": float(np.max(crest)),
                      "kurtosis": float(np.mean(z ** 4)), "top_channel": int(chan),
                      "w_min": float(arrays[f"w_{i}"].min()), "w_max": float(arrays[f"w_{i}"].max())})
    names = np.array([n for n, _, _ in norms])
    os.makedirs(OUT_DIR, exist_ok=True)
    np.savez_compressed(os.path.join(OUT_DIR, "activations.npz"), names=names, model=np.array(args.model), **arrays)
    print(f"-> {os.path.join(OUT_DIR, 'activations.npz')}  ({len(norms)} norm layers)")
    write_csv(os.path.join(OUT_DIR, "act_stats.csv"), stats)


def cmd_act_error(args):
    path = args.activations or os.path.join(OUT_DIR, "activations.npz")
    d = np.load(path, allow_pickle=False)
    nl = len(d["names"])
    overrides = parse_overrides(args.llm_overrides)
    rows = []
    for p in select(args.points):
        c = point_cfg(p, overrides)
        t0 = time.time()
        ref_all, got_all, sat = [], [], []
        for i in range(nl):
            x, w, eps = d[f"x_{i}"].astype(np.float64), d[f"w_{i}"].astype(np.float64), float(d[f"eps_{i}"])
            if x.shape[1] > c.max_len:
                raise SystemExit(f"hidden size {x.shape[1]} > MAX_LEN {c.max_len}; add MAX_LEN=... to --llm-overrides")
            ref = rf.rmsnorm_float_rows(x, w, eps)
            got, info = rf.rmsnorm_emulate(x, w, eps, c)
            ref_all.append(ref)
            got_all.append(got)
            sat.append(info["out_sat_frac"])
        ref, got = np.concatenate([r.ravel() for r in ref_all]), np.concatenate([g.ravel() for g in got_all])
        rel = np.abs(got - ref) / np.maximum(np.abs(ref), 1e-3)
        per_layer = [snr_db(r.ravel(), g.ravel()) for r, g in zip(ref_all, got_all)]
        row = {"name": p[0], "axis": p[1], "label": p[2], "snr_db": round(snr_db(ref, got), 2),
               "worst_layer_snr_db": round(min(per_layer), 2), "rel_err_p99": float(np.quantile(rel, 0.99)),
               "out_sat_frac": float(np.mean(sat))}
        rows.append(row)
        print(f"  {p[0]:<15} SNR {row['snr_db']:7.2f} dB  worst layer {row['worst_layer_snr_db']:7.2f} dB  "
              f"sat {row['out_sat_frac']:.2e}  ({time.time() - t0:.1f}s)", flush=True)
    write_csv(args.out or os.path.join(OUT_DIR, "act_error.csv"), rows)


def cmd_ppl(args, stats_mode=False):
    device = pick_device(args.device)
    model, tok = load_model(args.model, device)
    norms = norm_modules(model)
    chunks = token_chunks(tok, load_text(args), args.seq_len, args.max_chunks)
    print(f"{args.model} on {device}: {len(norms)} RMSNorm layers, {len(chunks)} x {args.seq_len} tokens")
    base_ppl = perplexity(model, chunks, device)
    with NormPatch(norms, None, mode="float"):
        float_ppl = perplexity(model, chunks, device)
    print(f"  reference: model {base_ppl:.4f}, float64 RMSNorm {float_ppl:.4f}")
    overrides = parse_overrides(args.llm_overrides)
    rows = [{"name": "float_ref", "kind": "ref", "frac": 1.0, "ppl": base_ppl, "delta_ppl": 0.0}]
    if stats_mode:
        base = select("base")[0]
        cases = [("stride", 1.0 / (1 << s), rf.StatCfg(stride_log2=s)) for s in range(1, 5)]
        hidden = norms[0][1].weight.numel()
        cases += [("prefix", 1.0 / k, rf.StatCfg(stat_len=hidden // k)) for k in (2, 4, 8, 16)]
        cases = [("full", 1.0, rf.StatCfg())] + cases
        for kind, frac, st in cases:
            c = point_cfg(base, overrides)
            t0 = time.time()
            with NormPatch(norms, c, stat=st) as patch:
                ppl = perplexity(model, chunks, device)
            rows.append({"name": f"{kind}_{frac:g}", "kind": kind, "frac": frac, "ppl": ppl,
                         "delta_ppl": ppl - base_ppl, "out_sat_frac": patch.out_sat / max(patch.calls, 1)})
            print(f"  {kind:<7} frac {frac:<7g} ppl {ppl:.4f} ({ppl - base_ppl:+.4f})  {time.time() - t0:.0f}s",
                  flush=True)
        write_csv(args.out or os.path.join(OUT_DIR, "stats_ppl.csv"), rows)
        return
    for p in select(args.points):
        c = point_cfg(p, overrides)
        t0 = time.time()
        with NormPatch(norms, c) as patch:
            ppl = perplexity(model, chunks, device)
        rows.append({"name": p[0], "axis": p[1], "label": p[2], "kind": "point", "frac": 1.0, "ppl": ppl,
                     "delta_ppl": ppl - base_ppl, "out_sat_frac": patch.out_sat / max(patch.calls, 1),
                     "gamma_sat_frac": patch.gamma_sat / max(patch.calls, 1)})
        print(f"  {p[0]:<15} ppl {ppl:.4f} ({ppl - base_ppl:+.4f})  {time.time() - t0:.0f}s", flush=True)
    write_csv(args.out or os.path.join(OUT_DIR, "points_ppl.csv"), rows)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["activations", "act-error", "ppl", "ppl-stats"])
    ap.add_argument("--model", default="Qwen/Qwen2.5-0.5B")
    ap.add_argument("--points", default="all")
    ap.add_argument("--llm-overrides", default="GAMMA_FRAC=10 OUT_WIDTH=24 OUT_FRAC=12")
    ap.add_argument("--device", default="auto")
    ap.add_argument("--seq-len", type=int, default=512)
    ap.add_argument("--max-chunks", type=int, default=20)
    ap.add_argument("--rows-per-layer", type=int, default=256)
    ap.add_argument("--text-file", default=None)
    ap.add_argument("--activations", default=None)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    if args.cmd == "activations":
        cmd_activations(args)
    elif args.cmd == "act-error":
        cmd_act_error(args)
    elif args.cmd == "ppl":
        cmd_ppl(args)
    else:
        cmd_ppl(args, stats_mode=True)


if __name__ == "__main__":
    main()
