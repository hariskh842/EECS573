#!/usr/bin/env python3
"""Copy a Liberty file, adding `dont_use : true;` to cells matching patterns.

Same idea as OpenROAD-flow-scripts' markDontUse.py: Yosys/ABC (abc -liberty)
and dfflibmap honour the dont_use attribute, so the mapper never picks probe
cells or multi-power-domain (lpflow) cells.

  mark_dont_use.py --in X.lib --out Y.lib --pattern 'probe' --pattern 'lpflow'
"""
import argparse
import re


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--in", dest="src", required=True)
    ap.add_argument("--out", dest="dst", required=True)
    ap.add_argument("--pattern", action="append", default=[], help="regex matched against cell names")
    args = ap.parse_args()

    pats = [re.compile(p) for p in args.pattern]
    cell_re = re.compile(r'^(\s*)cell\s*\(\s*"?([^")\s]+)"?\s*\)\s*\{\s*$')
    marked = []
    with open(args.src) as fin, open(args.dst, "w") as fout:
        for line in fin:
            fout.write(line)
            m = cell_re.match(line)
            if m and any(p.search(m.group(2)) for p in pats):
                fout.write(f"{m.group(1)}    dont_use : true;\n")
                marked.append(m.group(2))
    print(f"mark_dont_use: marked {len(marked)} cells dont_use -> {args.dst}")


if __name__ == "__main__":
    main()
