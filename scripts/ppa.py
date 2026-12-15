#!/usr/bin/env python3
"""Static timing and power estimate of a Yosys netlist -- no OpenSTA needed.

A small, self-contained STA in the style of OpenSTA's pre-layout analysis:

  * Liberty NLDM delay/slew tables (sky130_fd_sc_hd, TT 1.8 V 25 C), rise/fall
    and unateness per arc, bilinear interpolation with linear extrapolation.
  * Net load = sink pin capacitances + the library's default wire-load model
    ("Small", by fanout) + 5 fF on top-level outputs. No placement, no
    buffering, ideal clock (zero skew, 50 ps slew).
  * Launch: flop clock-to-Q arcs, top-level inputs (arrival 0) and the SRAM
    read ports. Capture: flop setup arcs, SRAM input setup, top-level outputs.
    Asynchronous reset (recovery/removal) is not timed.
  * SRAM black boxes use OpenRAM's sky130_sram_1kbyte_1rw1r_32x256_8 timing
    (the macro the area model uses): dout 0.368 ns after the FALLING clock
    edge, input setup 0.103 ns, macro minimum period 1.791 ns.
  * The minimum period is solved directly: an endpoint reached d ns after a
    launch edge at phase l (0 = rising, 0.5 = falling) and captured at phase c
    needs T >= (d + setup) / (c - l).

Power (logic only; SRAM macros excluded) is vectorless, like OpenSTA's
`set_power_activity -global`: every data net toggles ACT times per cycle, the
clock net twice. Components: Liberty internal power (output arcs and input
pins), net switching 0.5*C*V^2 per transition, and cell leakage.

Usage:
  ppa.py --lib sky130.lib --netlist netlist.v [--top rmsnorm_top]
         [--activity 0.1] [--freq-mhz 100] [--out DIR]
Writes DIR/ppa.json and DIR/ppa_timing.rpt (critical path).
"""
import argparse
import bisect
import json
import math
import os
import pickle
import re
import sys
from collections import defaultdict

# --------------------------------------------------------------------------- liberty
_TOK = re.compile(r'/\*.*?\*/|"(?:[^"\\]|\\.)*"|\\\s*\n|[{}();:,]|[^\s{}();:,"\\]+', re.S)


def _tokens(text):
    for m in _TOK.finditer(text):
        t = m.group(0)
        if t.startswith("/*") or t.startswith("\\"):
            continue
        yield t


def parse_liberty_tree(text):
    """Generic Liberty parser -> nested dicts: {'type','args','attrs','groups'}."""
    root = {"type": "root", "args": [], "attrs": {}, "groups": []}
    stack = [root]
    toks = list(_tokens(text))
    i, n = 0, len(toks)
    while i < n:
        t = toks[i]
        if t == "}":
            stack.pop()
            i += 1
            continue
        if t == ";":
            i += 1
            continue
        name = t
        if i + 1 < n and toks[i + 1] == ":":          # simple attribute
            j = i + 2
            val = []
            while toks[j] != ";":
                val.append(toks[j])
                j += 1
            stack[-1]["attrs"][name] = " ".join(val).strip('"')
            i = j + 1
            continue
        if i + 1 < n and toks[i + 1] == "(":          # group or complex attribute
            j = i + 2
            args = []
            while toks[j] != ")":
                if toks[j] != ",":
                    args.append(toks[j].strip('"'))
                j += 1
            j += 1
            if j < n and toks[j] == "{":
                g = {"type": name, "args": args, "attrs": {}, "groups": []}
                stack[-1]["groups"].append(g)
                stack.append(g)
                i = j + 1
            else:
                stack[-1]["attrs"].setdefault(name, []).append(args)
                i = j
            continue
        i += 1                                          # stray token
    return root


class Table:
    """NLDM lookup table with named axes; bilinear interpolation / extrapolation."""
    __slots__ = ("vars", "i1", "i2", "v")

    def __init__(self, g, templates):
        tpl = templates.get(g["args"][0] if g["args"] else "", {})
        self.vars = (tpl.get("variable_1"), tpl.get("variable_2"))
        a = g["attrs"]

        def nums(s):
            return [float(x) for x in re.split(r"[,\s]+", s.strip()) if x]

        self.i1 = nums(a["index_1"][0][0]) if "index_1" in a else tpl.get("index_1", [0.0])
        self.i2 = nums(a["index_2"][0][0]) if "index_2" in a else tpl.get("index_2", None)
        rows = [nums(r) for r in a["values"][0]]
        if self.i2 is None:
            self.v = rows[0] if len(rows) == 1 else [r[0] for r in rows]
        else:
            self.v = rows

    @staticmethod
    def _seg(idx, x):
        if len(idx) == 1:
            return 0, 0, 0.0
        k = bisect.bisect_right(idx, x) - 1
        k = min(max(k, 0), len(idx) - 2)
        x0, x1 = idx[k], idx[k + 1]
        return k, k + 1, (x - x0) / (x1 - x0)

    def lookup(self, **kw):
        """kw: values for the template variables (input_net_transition=..., etc.)."""
        x = kw.get(self.vars[0], 0.0) if self.vars[0] else 0.0
        if self.i2 is None:
            a, b, f = self._seg(self.i1, x)
            return self.v[a] + (self.v[b] - self.v[a]) * f
        y = kw.get(self.vars[1], 0.0)
        a, b, f = self._seg(self.i1, x)
        c, d, g = self._seg(self.i2, y)
        v = self.v
        top = v[a][c] + (v[a][d] - v[a][c]) * g
        bot = v[b][c] + (v[b][d] - v[b][c]) * g
        return top + (bot - top) * f


def load_liberty(path):
    cache = path + ".ppa.pkl"
    if os.path.exists(cache) and os.path.getmtime(cache) >= os.path.getmtime(path):
        with open(cache, "rb") as f:
            return pickle.load(f)
    tree = parse_liberty_tree(open(path).read())
    lib = tree["groups"][0]
    templates = {}
    for g in lib["groups"]:
        if g["type"] in ("lu_table_template", "power_lut_template"):
            t = dict(g["attrs"])
            for k in ("index_1", "index_2"):
                if k in t:
                    t[k] = [float(x) for x in re.split(r"[,\s]+", t[k][0][0]) if x]
            templates[g["args"][0]] = t
    wl = None
    for g in lib["groups"]:
        if g["type"] == "wire_load" and g["args"][0] == lib["attrs"].get("default_wire_load", "Small"):
            fl = sorted((int(float(a[0])), float(a[1])) for a in g["attrs"]["fanout_length"])
            wl = {"cap": float(g["attrs"]["capacitance"]), "slope": float(g["attrs"]["slope"]), "fl": fl}
    cells = {}
    for c in lib["groups"]:
        if c["type"] != "cell":
            continue
        cell = {"area": float(c["attrs"].get("area", 0)),
                "leak": float(c["attrs"].get("cell_leakage_power", 0)),
                "seq": any(g["type"] in ("ff", "latch", "ff_bank", "latch_bank") for g in c["groups"]),
                "pins": {}}
        for p in c["groups"]:
            if p["type"] != "pin":
                continue
            pa = p["attrs"]
            pin = {"dir": pa.get("direction", "input"),
                   "cap": float(pa.get("capacitance", 0)),
                   "clock": pa.get("clock", "false") == "true",
                   "arcs": [], "checks": [], "pwr": []}
            for g in p["groups"]:
                if g["type"] == "timing":
                    ga = g["attrs"]
                    tt = ga.get("timing_type", "combinational")
                    tabs = {t["type"]: Table(t, templates) for t in g["groups"]}
                    rec = {"rel": ga.get("related_pin", ""), "type": tt,
                           "sense": ga.get("timing_sense", "non_unate"), "t": tabs}
                    if tt in ("setup_rising", "setup_falling"):
                        pin["checks"].append(rec)
                    elif tt in ("combinational", "rising_edge", "falling_edge",
                                "combinational_rise", "combinational_fall"):
                        pin["arcs"].append(rec)
                elif g["type"] == "internal_power":
                    tabs = {t["type"]: Table(t, templates) for t in g["groups"]}
                    pin["pwr"].append({"rel": g["attrs"].get("related_pin", ""), "t": tabs})
            cell["pins"][p["args"][0]] = pin
        cells[c["args"][0]] = cell
    out = {"cells": cells, "wl": wl, "voltage": 1.8}
    try:
        with open(cache, "wb") as f:
            pickle.dump(out, f)
    except OSError:
        pass
    return out


# --------------------------------------------------------------------------- netlist
_ID = r"(?:\\\S+|[A-Za-z_][\w$]*)"
_DECL = re.compile(r"^\s*(input|output|inout|wire|reg)\s+(?:signed\s+)?(?:\[\s*(-?\d+)\s*:\s*(-?\d+)\s*\]\s*)?(" + _ID + r")\s*;")
_MOD = re.compile(r"^\s*module\s+(" + _ID + r")\s*\(", re.M)


def _etok(expr):
    toks, i = [], 0
    while i < len(expr):
        c = expr[i]
        if c.isspace():
            i += 1
        elif c in "{},":
            toks.append(c)
            i += 1
        elif c == "[":
            j = expr.index("]", i)
            toks.append(expr[i:j + 1])
            i = j + 1
        elif c == "\\":
            j = i
            while j < len(expr) and not expr[j].isspace():
                j += 1
            toks.append(expr[i:j])
            i = j
        else:
            m = re.match(r"\d+'[sS]?[bBhHdDoO][0-9a-fA-FxXzZ_?]+|\d+|[A-Za-z_][\w$]*", expr[i:])
            if not m:
                raise ValueError(f"cannot parse expression {expr!r}")
            toks.append(m.group(0))
            i += len(m.group(0))
    return toks


def _const_bits(t):
    w, _, v = t.partition("'")
    w = int(w)
    base, digs = v[0].lower(), v[1:].replace("_", "")
    if base == "s":
        base, digs = digs[0].lower(), digs[1:]
    if any(ch in "xXzZ?" for ch in digs):
        return ["0"] * w
    val = int(digs, {"b": 2, "h": 16, "d": 10, "o": 8}[base])
    return ["1" if (val >> (w - 1 - k)) & 1 else "0" for k in range(w)]


class Module:
    def __init__(self, name, text):
        self.name = name
        self.decl = {}          # name -> (msb, lsb) or None
        self.ports = []         # ordered port names with direction
        self.dirs = {}
        self.assigns = []       # (lhs, rhs) expressions
        self.insts = []         # (type, name, {port: expr})
        lines = text[text.index(";") + 1:].splitlines()      # skip the module header
        stmts = []
        cur = ""
        for line in lines:
            s = line.strip()
            if not s or s.startswith("//"):
                continue
            cur += " " + s if cur else s
            if cur.endswith(";"):
                stmts.append(cur)
                cur = ""
        for s in stmts:
            m = _DECL.match(s)
            if m:
                kind, msb, lsb, nm = m.groups()
                if kind in ("input", "output", "inout"):
                    self.dirs[nm] = kind
                    self.ports.append(nm)
                if msb is not None:
                    self.decl[nm] = (int(msb), int(lsb))
                else:
                    self.decl.setdefault(nm, None)
                continue
            if s.startswith("assign "):
                lhs, rhs = s[len("assign "):-1].split("=", 1)
                self.assigns.append((lhs.strip(), rhs.strip()))
                continue
            if s.startswith("endmodule"):
                continue
            # instance:  TYPE [#( ... )] NAME ( .p(e), ... );
            typ = s.split()[0]
            rest = s[len(typ):].strip()
            if rest.startswith("#"):
                depth = 0
                for k in range(rest.index("("), len(rest)):
                    depth += rest[k] == "("
                    depth -= rest[k] == ")"
                    if depth == 0:
                        break
                rest = rest[k + 1:].strip()
            iname, plist = rest.split("(", 1)
            conns = {}
            for pm in re.finditer(r"\.(\w+)\s*\(\s*(.*?)\s*\)\s*(?=,|\)\s*;)", plist):
                conns[pm.group(1)] = pm.group(2)
            self.insts.append((typ, iname.strip(), conns))

    def bits(self, name):
        r = self.decl.get(name)
        if r is None:
            return [name]
        msb, lsb = r
        step = -1 if msb >= lsb else 1
        return [f"{name}[{k}]" for k in range(msb, lsb + step, step)]

    def expr_bits(self, expr):
        out, toks, k = [], _etok(expr), 0
        while k < len(toks):
            t = toks[k]
            if t in "{},":
                k += 1
                continue
            if re.match(r"\d+'", t):
                out += ["'" + b for b in _const_bits(t)]
                k += 1
                continue
            nxt = toks[k + 1] if k + 1 < len(toks) else ""
            if nxt.startswith("["):
                inner = nxt[1:-1]
                if ":" in inner:
                    a, b = (int(x) for x in inner.split(":"))
                    step = -1 if a >= b else 1
                    out += [f"{t}[{x}]" for x in range(a, b + step, step)]
                else:
                    out.append(f"{t}[{int(inner)}]")
                k += 2
            else:
                out += self.bits(t)
                k += 1
        return out


def read_netlist(path):
    text = open(path).read()
    mods = {}
    starts = [m.start() for m in _MOD.finditer(text)]
    for a, b in zip(starts, starts[1:] + [len(text)]):
        chunk = text[a:b]
        end = chunk.find("endmodule")
        chunk = chunk[:end + len("endmodule")]
        name = _MOD.match(chunk).group(1)
        mods[name] = Module(name, chunk)
    return mods


class UF:
    def __init__(self):
        self.p = {}

    def find(self, x):
        p = self.p
        r = x
        while p.get(r, r) != r:
            r = p[r]
        while p.get(x, x) != r:
            p[x], x = r, p[x]
        return r

    def union(self, a, b):
        ra, rb = self.find(a), self.find(b)
        if ra == rb:
            return
        # constants win so that tied nets resolve to them
        if rb.startswith("'"):
            ra, rb = rb, ra
        self.p[rb] = ra


def flatten(mods, top, libcells):
    uf = UF()
    leaves = []                       # (inst path, cell type, {pin: net})

    def walk(mname, prefix):
        m = mods[mname]
        q = (lambda b: b if b.startswith("'") else prefix + b)
        for lhs, rhs in m.assigns:
            lb, rb = m.expr_bits(lhs), m.expr_bits(rhs)
            for x, y in zip(lb, rb[-len(lb):] if len(rb) >= len(lb) else ["'0"] * (len(lb) - len(rb)) + rb):
                uf.union(q(x), q(y))
        for typ, iname, conns in m.insts:
            ipath = prefix + iname.lstrip("\\") + "."
            if typ in mods:
                child = mods[typ]
                for port, expr in conns.items():
                    cb = child.bits(port)
                    pb = m.expr_bits(expr)
                    if len(pb) < len(cb):
                        pb = ["'0"] * (len(cb) - len(pb)) + pb
                    for x, y in zip(cb, pb[-len(cb):]):
                        uf.union(ipath + x, q(y))
                walk(typ, ipath)
            else:
                pins = {}
                for port, expr in conns.items():
                    pb = m.expr_bits(expr)
                    if typ in libcells:
                        pins[port] = q(pb[-1])
                    else:
                        pins[port] = [q(b) for b in pb]
                leaves.append((ipath[:-1], typ, pins))

    walk(top, "")
    return uf, leaves, mods[top]


# --------------------------------------------------------------------------- analysis
SRAM_TCQ, SRAM_SETUP, SRAM_SLEW, SRAM_MIN_PERIOD = 0.368, 0.103, 0.05, 1.791
CLK_SLEW, IN_SLEW, OUT_LOAD = 0.05, 0.05, 0.005
NEG = -1e30


def wire_cap(wl, fanout):
    if not wl or fanout == 0:
        return 0.0
    fl = wl["fl"]
    if fanout <= fl[-1][0]:
        length = dict(fl).get(fanout)
        if length is None:
            length = fl[-1][1]
    else:
        length = fl[-1][1] + (fanout - fl[-1][0]) * wl["slope"]
    return length * wl["cap"]


def analyze(lib, netlist, top="rmsnorm_top", activity=0.1, freq_mhz=100.0):
    cells, wl, V = lib["cells"], lib["wl"], lib["voltage"]
    mods = read_netlist(netlist)
    uf, leaves, topm = flatten(mods, top, cells)
    F = uf.find

    # ---- net connectivity ---------------------------------------------------
    drivers = {}                      # net -> ("cell", idx, pin) | ("in",) | ("sram", idx)
    sinks = defaultdict(list)         # net -> [(idx, pin)]
    cap = defaultdict(float)
    unknown = defaultdict(int)
    srams = []
    for idx, (path, typ, pins) in enumerate(leaves):
        if typ not in cells:
            if "rmsnorm_sram" in typ:
                srams.append(idx)
                for b in pins.get("rdata_o", []):
                    drivers[F(b)] = ("sram", idx)
                for p in ("we_i", "re_i", "waddr_i", "raddr_i", "wdata_i"):
                    for b in pins.get(p, []):
                        sinks[F(b)].append((idx, p))
                        cap[F(b)] += 0.007
            else:
                unknown[typ] += 1
            continue
        c = cells[typ]
        for p, net in pins.items():
            pin = c["pins"].get(p)
            if pin is None:
                continue
            n = F(net)
            if pin["dir"] == "output":
                drivers[n] = ("cell", idx, p)
            else:
                sinks[n].append((idx, p))
                cap[n] += pin["cap"]
    if unknown:
        raise SystemExit(f"ppa: cells not in the liberty file: {dict(unknown)}")

    clk_nets = {F(b) for b in topm.bits("clk_i")}
    in_nets, out_nets = set(), set()
    for p in topm.ports:
        for b in topm.bits(p):
            n = F(b)
            if topm.dirs[p] == "input":
                if n not in clk_nets:
                    in_nets.add(n)
                    drivers.setdefault(n, ("in",))
            elif topm.dirs[p] == "output":
                out_nets.add(n)
                cap[n] += OUT_LOAD
    for n, s in sinks.items():
        cap[n] += wire_cap(wl, len(s) + (1 if n in out_nets else 0))

    # ---- arrival propagation: per net, per launch phase, per edge -------------
    # arr[net] = {phase: [rise_arr, fall_arr, rise_slew, fall_slew, pred_r, pred_f]}
    arr = defaultdict(dict)

    def put(n, ph, rf, a, s, pred):
        e = arr[n].get(ph)
        if e is None:
            e = [NEG, NEG, IN_SLEW, IN_SLEW, None, None]
            arr[n][ph] = e
        if a > e[rf]:
            e[rf], e[2 + rf], e[4 + rf] = a, s, pred

    for n in in_nets:
        for rf in (0, 1):
            put(n, 0.0, rf, 0.0, IN_SLEW, ("input", n))
    for idx in srams:
        for b in leaves[idx][2].get("rdata_o", []):
            for rf in (0, 1):
                put(F(b), 0.5, rf, SRAM_TCQ, SRAM_SLEW, ("sram", leaves[idx][0]))

    # launch arcs of sequential cells, and the combinational graph
    comb_out = defaultdict(list)      # input net -> [cell idx]
    indeg = {}
    seq_idx = []
    for idx, (path, typ, pins) in enumerate(leaves):
        if typ not in cells:
            continue
        c = cells[typ]
        outs = [p for p in pins if c["pins"].get(p, {}).get("dir") == "output"]
        if c["seq"]:
            seq_idx.append(idx)
            for p in outs:
                n = F(pins[p])
                for a in c["pins"][p]["arcs"]:
                    if a["type"] not in ("rising_edge", "falling_edge"):
                        continue
                    ph = 0.0 if a["type"] == "rising_edge" else 0.5
                    for rf, key, skey in ((0, "cell_rise", "rise_transition"), (1, "cell_fall", "fall_transition")):
                        if key in a["t"]:
                            d = a["t"][key].lookup(input_net_transition=CLK_SLEW, total_output_net_capacitance=cap[n])
                            s = a["t"][skey].lookup(input_net_transition=CLK_SLEW, total_output_net_capacitance=cap[n])
                            put(n, ph, rf, d, s, ("launch", path, p))
            continue
        ins = {F(pins[p]) for p in pins if c["pins"].get(p, {}).get("dir") == "input"}
        ins = {n for n in ins if not n.startswith("'")}
        indeg[idx] = 0
        for n in ins:
            comb_out[n].append(idx)
        indeg[idx] = len(ins)

    # Kahn topological order over combinational cells (nets are the edges)
    remaining = dict(indeg)
    order, stack = [], []
    done_nets = set()

    def release(n):
        if n in done_nets:
            return
        done_nets.add(n)
        for idx in comb_out.get(n, ()):
            remaining[idx] -= 1
            if remaining[idx] == 0:
                stack.append(idx)

    # nets not driven by a combinational cell are sources
    comb_driven = {n for n, d in drivers.items() if d[0] == "cell" and not cells[leaves[d[1]][1]]["seq"]}
    all_nets = set(sinks) | set(drivers)
    for n in all_nets:
        if n not in comb_driven:
            release(n)
    for idx, k in indeg.items():
        if k == 0:
            stack.append(idx)
    while stack:
        idx = stack.pop()
        order.append(idx)
        path, typ, pins = leaves[idx]
        for p, net in pins.items():
            if cells[typ]["pins"].get(p, {}).get("dir") == "output":
                release(F(net))
    loops = len(indeg) - len(order)

    # propagate in topological order
    for idx in order:
        path, typ, pins = leaves[idx]
        c = cells[typ]
        for p, net in pins.items():
            pin = c["pins"].get(p)
            if pin is None or pin["dir"] != "output":
                continue
            on = F(net)
            load = cap[on]
            for a in pin["arcs"]:
                if a["type"] not in ("combinational", "combinational_rise", "combinational_fall"):
                    continue
                rel = pins.get(a["rel"])
                if rel is None:
                    continue
                inn = F(rel)
                src = arr.get(inn)
                if not src:
                    continue
                for ph, e in list(src.items()):
                    for orf, key, skey in ((0, "cell_rise", "rise_transition"), (1, "cell_fall", "fall_transition")):
                        if key not in a["t"]:
                            continue
                        sense = a["sense"]
                        irfs = (orf,) if sense == "positive_unate" else (1 - orf,) if sense == "negative_unate" else (0, 1)
                        for irf in irfs:
                            ia = e[irf]
                            if ia <= NEG / 2:
                                continue
                            sl = e[2 + irf]
                            d = a["t"][key].lookup(input_net_transition=sl, total_output_net_capacitance=load)
                            s = a["t"][skey].lookup(input_net_transition=sl, total_output_net_capacitance=load)
                            put(on, ph, orf, ia + d, s, ("arc", path, a["rel"], p, inn, irf, d))

    # ---- endpoints -------------------------------------------------------------
    worst = []                        # (required period, description, net, phase, rf)

    def need(dly, setup, launch, capture):
        span = capture - launch
        if span <= 0:
            span += 1.0
        return (dly + setup) / span

    for idx in seq_idx:
        path, typ, pins = leaves[idx]
        c = cells[typ]
        for p, net in pins.items():
            pin = c["pins"].get(p)
            if pin is None or pin["dir"] != "input" or not pin["checks"]:
                continue
            n = F(net)
            if n not in arr:
                continue
            for chk in pin["checks"]:
                capph = 1.0 if chk["type"] == "setup_rising" else 0.5
                for ph, e in arr[n].items():
                    for rf, key in ((0, "rise_constraint"), (1, "fall_constraint")):
                        if e[rf] <= NEG / 2 or key not in chk["t"]:
                            continue
                        su = chk["t"][key].lookup(related_pin_transition=CLK_SLEW,
                                                  constrained_pin_transition=e[2 + rf])
                        worst.append((need(e[rf], su, ph, capph), f"{path}/{p}", n, ph, rf, su))
    for idx in srams:
        path, typ, pins = leaves[idx]
        for p in ("we_i", "re_i", "waddr_i", "raddr_i", "wdata_i"):
            for b in pins.get(p, []):
                n = F(b)
                for ph, e in arr.get(n, {}).items():
                    for rf in (0, 1):
                        if e[rf] > NEG / 2:
                            worst.append((need(e[rf], SRAM_SETUP, ph, 1.0), f"{path}/{p} (SRAM)", n, ph, rf, SRAM_SETUP))
    for n in out_nets:
        for ph, e in arr.get(n, {}).items():
            for rf in (0, 1):
                if e[rf] > NEG / 2:
                    worst.append((need(e[rf], 0.0, ph, 1.0), "output port", n, ph, rf, 0.0))

    worst.sort(key=lambda w: -w[0])
    t_logic = worst[0][0] if worst else 0.0
    t_min = max(t_logic, SRAM_MIN_PERIOD if srams else 0.0)

    # reg-to-reg only (excludes top-level input/output paths), for reference
    def is_io(w):
        return w[1] == "output port" or _trace(arr, w[2], w[3], w[4])[0][0] == "input"

    t_internal = 0.0
    for w in worst:
        if not is_io(w):
            t_internal = w[0]
            break

    # worst required period per endpoint block (u_core, u_core.u_rsqrt, u_csr, ...)
    by_block = {}
    for w in worst:
        inst = w[1].split("/")[0] if "/" in w[1] else "(outputs)"
        blk = module_of(inst) if "." in inst else "(top)"
        if blk not in by_block:
            by_block[blk] = round(w[0], 4)

    crit = []
    if worst:
        w = worst[0]
        steps = _trace(arr, w[2], w[3], w[4])
        crit = {"endpoint": w[1], "launch_phase": w[3], "setup_ns": w[5], "period_ns": w[0], "steps": steps}

    # ---- power -------------------------------------------------------------------
    leak_nw = 0.0
    e_int = 0.0                       # pJ per cycle
    e_sw = 0.0
    e_clk = 0.0                       # clock pins + clock net, part of e_int + e_sw
    for idx, (path, typ, pins) in enumerate(leaves):
        if typ not in cells:
            continue
        c = cells[typ]
        leak_nw += c["leak"]
        for p, net in pins.items():
            pin = c["pins"].get(p)
            if pin is None or not pin["pwr"]:
                continue
            n = F(net)
            if pin["dir"] == "output":
                tog = activity
                es = []
                for g in pin["pwr"]:
                    rel = pins.get(g["rel"])
                    sl = CLK_SLEW if rel is None else _slew(arr, F(rel))
                    vals = [t.lookup(input_transition_time=sl, total_output_net_capacitance=cap[n])
                            for t in g["t"].values()]
                    if vals:
                        es.append(sum(vals) / len(vals))
                if es:
                    e_int += tog * sum(es) / len(es)
            else:
                tog = 2.0 if n in clk_nets else activity
                es = []
                for g in pin["pwr"]:
                    vals = [t.lookup(input_transition_time=CLK_SLEW if n in clk_nets else _slew(arr, n))
                            for t in g["t"].values()]
                    if vals:
                        es.append(sum(vals) / len(vals))
                if es:
                    e_int += tog * sum(es) / len(es)
                    if n in clk_nets:
                        e_clk += tog * sum(es) / len(es)
    for n, cval in cap.items():
        if n.startswith("'"):
            continue
        tog = 2.0 if n in clk_nets else activity
        e_sw += tog * 0.5 * cval * V * V
        if n in clk_nets:
            e_clk += tog * 0.5 * cval * V * V
    clk_cap = sum(cap[n] for n in clk_nets)

    area = sum(cells[t]["area"] for _, t, _ in leaves if t in cells)
    flops = len(seq_idx)
    p_dyn_uw = (e_int + e_sw) * freq_mhz          # pJ/cycle * MHz = uW
    return {
        "cells": sum(1 for _, t, _ in leaves if t in cells), "flops": flops, "srams": len(srams),
        "area_um2": area, "comb_loops": loops,
        "min_period_ns": t_min, "logic_period_ns": t_logic, "internal_period_ns": t_internal,
        "fmax_mhz": 1000.0 / t_min if t_min > 0 else None,
        "sram_limited": bool(srams) and t_logic < SRAM_MIN_PERIOD,
        "activity": activity, "freq_mhz": freq_mhz,
        "energy_int_pj_per_cycle": e_int, "energy_sw_pj_per_cycle": e_sw,
        "energy_dyn_pj_per_cycle": e_int + e_sw,
        "energy_clk_pj_per_cycle": e_clk,
        "clock_cap_pf": clk_cap,
        "leakage_uw": leak_nw / 1000.0,
        "power_dyn_mw": p_dyn_uw / 1000.0,
        "power_mw": (p_dyn_uw + leak_nw / 1000.0) / 1000.0,
        "period_by_block_ns": by_block,
        "critical_path": crit,
    }


def _slew(arr, n):
    e = arr.get(n)
    if not e:
        return IN_SLEW
    best = max(e.values(), key=lambda x: max(x[0], x[1]))
    return best[2] if best[0] >= best[1] else best[3]


def _trace(arr, n, ph, rf):
    steps = []
    guard = 0
    while guard < 10000:
        guard += 1
        e = arr[n][ph]
        pred = e[4 + rf]
        if pred is None:
            break
        if pred[0] == "arc":
            _, path, rpin, opin, inn, irf, d = pred
            steps.append(("arc", path, rpin, opin, round(e[rf], 4), round(d, 4), "rf"[rf]))
            n, rf = inn, irf
            continue
        steps.append((pred[0],) + tuple(pred[1:]) + (round(e[rf], 4),))
        break
    return steps[::-1]


# --------------------------------------------------------------------------- report
def module_of(path):
    parts = path.split(".")
    return ".".join(parts[:-1]) or "(top)"


def write_report(res, path, netlist):
    cp = res["critical_path"]
    with open(path, "w") as f:
        f.write(f"# critical path of {netlist}\n")
        if not cp:
            f.write("no timed paths\n")
            return
        f.write(f"endpoint: {cp['endpoint']}   launch phase: {cp['launch_phase']}   "
                f"setup: {cp['setup_ns']:.3f} ns   -> min period {cp['period_ns']:.3f} ns\n\n")
        f.write(f"{'arrival':>9} {'incr':>7}  edge  instance (cell pin)\n")
        for s in cp["steps"]:
            if s[0] == "arc":
                _, ip, rpin, opin, a, d, rf = s
                f.write(f"{a:9.3f} {d:7.3f}  {rf:>4}  {ip} ({rpin}->{opin})\n")
            else:
                f.write(f"{s[-1]:9.3f} {'':7}  {'':>4}  start: {' '.join(str(x) for x in s[:-1])}\n")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lib", required=True)
    ap.add_argument("--netlist", required=True)
    ap.add_argument("--top", default="rmsnorm_top")
    ap.add_argument("--activity", type=float, default=0.1)
    ap.add_argument("--freq-mhz", type=float, default=100.0)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    lib = load_liberty(args.lib)
    res = analyze(lib, args.netlist, args.top, args.activity, args.freq_mhz)
    out = args.out or os.path.dirname(os.path.abspath(args.netlist))
    with open(os.path.join(out, "ppa.json"), "w") as f:
        json.dump(res, f, indent=1)
    write_report(res, os.path.join(out, "ppa_timing.rpt"), args.netlist)
    cp = res["critical_path"]
    mods = defaultdict(int)
    for s in (cp["steps"] if cp else []):
        if s[0] == "arc":
            mods[module_of(s[1])] += 1
    via = ", ".join(f"{m} x{k}" for m, k in sorted(mods.items(), key=lambda x: -x[1])[:3])
    print(f"ppa: {res['cells']} cells, {res['flops']} flops | min period {res['min_period_ns']:.3f} ns "
          f"(fmax {res['fmax_mhz']:.0f} MHz{', SRAM-limited' if res['sram_limited'] else ''}; "
          f"reg-to-reg {res['internal_period_ns']:.3f} ns) | "
          f"power @{args.freq_mhz:g} MHz, a={args.activity:g}: {res['power_mw']:.3f} mW "
          f"(leak {res['leakage_uw']:.1f} uW)")
    if cp:
        print(f"     critical path: {len(cp['steps']) - 1} cells via {via} -> {cp['endpoint']}")
    if res["comb_loops"]:
        print(f"ppa: warning: {res['comb_loops']} cells in combinational loops were not timed", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
