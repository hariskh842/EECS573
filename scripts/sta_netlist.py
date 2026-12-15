#!/usr/bin/env python3
"""Prepare a Yosys netlist for OpenSTA: give the SRAM black boxes a timing model.

The row-buffer and gamma memories are black boxes in the synthesized netlist,
so without a model every path through them would be untimed -- including the
x * mant multiplier that starts at the row buffer's read data. This script

  * renames every rmsnorm_sram instance to a width-specific stub cell
    (rmsnorm_sram_stub_a<A>_w<W>) and drops its parameters, and
  * writes a liberty file with one stub cell per (address, data) width.

Stub timing is copied from OpenRAM's sky130_sram_1kbyte_1rw1r_32x256_8
macro (TT, 1.8 V, 25 C), the same macro the area model uses:
  - inputs: setup 0.103 ns, hold -0.052 ns to the rising clock edge
  - dout:   valid 0.368 ns after the FALLING clock edge (OpenRAM reads on the
            rising edge and drives dout on the falling one), so the logic
            after a memory read gets half a clock period
  - minimum clock period of the macro: 1.791 ns (applied in sta.tcl)

Usage: sta_netlist.py netlist.v netlist_sta.v sram_stub.lib
"""
import re
import sys

SETUP_NS = 0.103
HOLD_NS = -0.052
CLK_Q_NS = 0.368       # dout delay after the falling clock edge, mid-table value
OUT_SLEW_NS = 0.05

SRAM_RE = re.compile(r"rmsnorm_sram")
DECL_RE = re.compile(r"^\s*(?:wire|input|output|inout|reg)\s+(?:signed\s+)?"
                     r"(?:\[\s*(-?\d+)\s*:\s*(-?\d+)\s*\]\s*)?(\\\S+|[A-Za-z_][\w$]*)\s*;")


def split_modules(text):
    return re.findall(r"(^\s*module\b.*?^\s*endmodule\b[^\n]*\n?)", text, re.S | re.M)


def tokenize(expr):
    """Tokens of a Yosys connection expression."""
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
        elif c == "\\":                       # escaped identifier ends at whitespace
            j = i
            while j < len(expr) and not expr[j].isspace():
                j += 1
            toks.append(expr[i:j])
            i = j
        else:
            m = re.match(r"\d+'[sS]?[bBhHdDoO][0-9a-fA-FxXzZ_?]+|\d+|[A-Za-z_][\w$]*", expr[i:])
            if not m:
                raise ValueError(f"cannot parse connection: {expr!r}")
            toks.append(m.group(0))
            i += len(m.group(0))
    return toks


def expr_width(expr, widths):
    """Bit width of a connection expression (identifiers, slices, constants, concats)."""
    total, toks, k = 0, tokenize(expr), 0
    while k < len(toks):
        t = toks[k]
        if t in "{},":
            k += 1
            continue
        if re.match(r"\d+'", t):
            total += int(t.split("'")[0])
            k += 1
            continue
        nxt = toks[k + 1] if k + 1 < len(toks) else ""
        if nxt.startswith("["):
            inner = nxt[1:-1]
            if ":" in inner:
                a, b = (int(x) for x in inner.split(":"))
                total += abs(a - b) + 1
            else:
                total += 1
            k += 2
        else:
            if t not in widths:
                raise KeyError(f"undeclared net {t!r} in {expr!r}")
            total += widths[t]
            k += 1
    return total


def transform_module(mod, cells):
    widths = {}
    for line in mod.splitlines():
        m = DECL_RE.match(line)
        if m:
            msb, lsb, name = m.groups()
            widths[name] = 1 if msb is None else abs(int(msb) - int(lsb)) + 1

    out, lines, i = [], mod.splitlines(keepends=True), 0
    while i < len(lines):
        line = lines[i]
        head = line.strip()
        if head and not head.startswith(("module", "wire", "input", "output", "reg", "assign", "//")) \
                and SRAM_RE.search(head.split()[0]):
            # Gather the whole instance (up to the line that closes the port list).
            j = i
            block = ""
            while True:
                block += lines[j]
                if lines[j].strip().endswith(");"):
                    break
                j += 1
            indent = re.match(r"\s*", line).group(0)
            body = block.strip()
            body = body[len(body.split()[0]):].strip()        # drop the type token
            if body.startswith("#"):                           # drop the parameter list
                depth, k = 0, body.index("(")
                for k in range(body.index("("), len(body)):
                    depth += body[k] == "("
                    depth -= body[k] == ")"
                    if depth == 0:
                        break
                body = body[k + 1:].strip()
            inst, plist = body.split("(", 1)
            inst = inst.strip()
            ports = dict(re.findall(r"\.(\w+)\s*\(\s*(.*?)\s*\)\s*(?=,|\)\s*;|$)", plist, re.S))
            for p in ("clk_i", "we_i", "waddr_i", "wdata_i", "re_i", "raddr_i", "rdata_o"):
                if p not in ports:
                    raise ValueError(f"SRAM instance {inst}: port {p} not connected")
            aw = expr_width(ports["waddr_i"], widths)
            dw = expr_width(ports["rdata_o"], widths)
            cell = f"rmsnorm_sram_stub_a{aw}_w{dw}"
            cells.add((aw, dw))
            conns = ",\n".join(f"{indent}    .{p}({ports[p]} )" for p in ports)  # space ends escaped ids
            out.append(f"{indent}{cell} {inst} (\n{conns}\n{indent});\n")
            i = j + 1
            continue
        out.append(line)
        i += 1
    return "".join(out)


def liberty(cells):
    def scalar(v):
        return f'values ("{v:.3f}");'

    def bus_type(n):
        return (f"  type (bus{n}) {{ base_type : array; data_type : bit; bit_width : {n}; "
                f"bit_from : {n - 1}; bit_to : 0; downto : true; }}\n")

    def in_pin(kind, name, n):
        timing = (f"      timing () {{ related_pin : \"clk_i\"; timing_type : setup_rising;\n"
                  f"        rise_constraint (scalar) {{ {scalar(SETUP_NS)} }}\n"
                  f"        fall_constraint (scalar) {{ {scalar(SETUP_NS)} }} }}\n"
                  f"      timing () {{ related_pin : \"clk_i\"; timing_type : hold_rising;\n"
                  f"        rise_constraint (scalar) {{ {scalar(HOLD_NS)} }}\n"
                  f"        fall_constraint (scalar) {{ {scalar(HOLD_NS)} }} }}\n")
        if kind == "bus":
            return (f"    bus ({name}) {{ bus_type : bus{n}; direction : input; capacitance : 0.007;\n"
                    f"{timing}    }}\n")
        return f"    pin ({name}) {{ direction : input; capacitance : 0.007;\n{timing}    }}\n"

    widths = sorted({n for c in cells for n in c if n > 1})
    s = ["/* Timing stubs for the rmsnorm_sram black boxes (generated by scripts/sta_netlist.py).",
         "   Values from OpenRAM sky130_sram_1kbyte_1rw1r_32x256_8, TT 1.8 V 25 C. */",
         "library (rmsnorm_sram_stub) {",
         "  delay_model : table_lookup;",
         '  time_unit : "1ns";', '  voltage_unit : "1V";', '  current_unit : "1mA";',
         '  pulling_resistance_unit : "1kohm";', '  leakage_power_unit : "1mW";',
         "  capacitive_load_unit (1, pf);",
         "  nom_process : 1.0; nom_voltage : 1.8; nom_temperature : 25;",
         "  input_threshold_pct_rise : 50; input_threshold_pct_fall : 50;",
         "  output_threshold_pct_rise : 50; output_threshold_pct_fall : 50;",
         "  slew_lower_threshold_pct_rise : 10; slew_upper_threshold_pct_rise : 90;",
         "  slew_lower_threshold_pct_fall : 10; slew_upper_threshold_pct_fall : 90;",
         "  default_max_transition : 1.5;"]
    s += [bus_type(n).rstrip("\n") for n in widths]
    for aw, dw in sorted(cells):
        s.append(f"  cell (rmsnorm_sram_stub_a{aw}_w{dw}) {{")
        s.append("    area : 0; dont_use : true; dont_touch : true;")
        s.append("    pin (clk_i) { direction : input; clock : true; capacitance : 0.02; }")
        for name, n in (("we_i", 1), ("re_i", 1), ("waddr_i", aw), ("raddr_i", aw), ("wdata_i", dw)):
            s.append(in_pin("bus" if n > 1 else "pin", name, n).rstrip("\n"))
        arc = (f"      timing () {{ related_pin : \"clk_i\"; timing_type : falling_edge;\n"
               f"        cell_rise (scalar) {{ {scalar(CLK_Q_NS)} }}\n"
               f"        cell_fall (scalar) {{ {scalar(CLK_Q_NS)} }}\n"
               f"        rise_transition (scalar) {{ {scalar(OUT_SLEW_NS)} }}\n"
               f"        fall_transition (scalar) {{ {scalar(OUT_SLEW_NS)} }} }}")
        if dw > 1:
            s.append(f"    bus (rdata_o) {{ bus_type : bus{dw}; direction : output;\n{arc}\n    }}")
        else:
            s.append(f"    pin (rdata_o) {{ direction : output;\n{arc}\n    }}")
        s.append("  }")
    s.append("}")
    return "\n".join(s) + "\n"


def main():
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    src, dst, lib = sys.argv[1:]
    text = open(src).read()
    cells = set()
    mods = split_modules(text)
    if not mods:
        print(f"sta_netlist: no modules found in {src}", file=sys.stderr)
        return 1
    new = []
    for mod in mods:
        first = mod.strip().split("\n", 1)[0]
        if SRAM_RE.search(first):          # a written-out black-box definition: drop it
            continue
        new.append(transform_module(mod, cells))
    if not cells:
        print("sta_netlist: warning: no rmsnorm_sram instances found", file=sys.stderr)
    open(dst, "w").write("".join(new))
    open(lib, "w").write(liberty(cells))
    print(f"sta_netlist: {len(cells)} SRAM stub cell type(s): " +
          ", ".join(f"{a}-bit addr x {w}-bit data" for a, w in sorted(cells)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
