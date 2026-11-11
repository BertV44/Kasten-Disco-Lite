#!/usr/bin/env python3
"""Infer a type tree from many KDL reports. Dev tool, not shipped."""
import json, sys, collections

class N:
    def __init__(s):
        s.types = set(); s.props = {}; s.n_obj = 0; s.keycount = collections.Counter()
        s.items = None; s.vals = collections.Counter(); s.n_arr = 0; s.arr_nonempty = 0
    def add(s, v):
        if v is None: s.types.add("null")
        elif isinstance(v, bool): s.types.add("boolean")
        elif isinstance(v, int): s.types.add("integer")
        elif isinstance(v, float): s.types.add("number")
        elif isinstance(v, str):
            s.types.add("string"); s.vals[v] += 1
        elif isinstance(v, list):
            s.types.add("array"); s.n_arr += 1
            if v and s.items is None: s.items = N()
            for e in v:
                s.arr_nonempty += 1
                s.items.add(e)
        elif isinstance(v, dict):
            s.types.add("object"); s.n_obj += 1
            for k, e in v.items():
                s.keycount[k] += 1
                s.props.setdefault(k, N()).add(e)

def ty(n):
    t = set(n.types)
    if "integer" in t and "number" in t: t.discard("integer")
    order = ["null", "boolean", "integer", "number", "string", "array", "object"]
    return sorted(t, key=order.index)

def emit(n, path="", in_array=False, depth=0):
    t = ty(n)
    s = {}
    if not t: return s  # never observed
    s["type"] = t[0] if len(t) == 1 else t
    if "string" in n.types and len(n.vals) <= 12 and len(n.vals) >= 1:
        s["x-observed"] = sorted(n.vals)
    if "object" in n.types:
        s["properties"] = {k: emit(c, path + "." + k, in_array, depth + 1) for k, c in sorted(n.props.items())}
        req = sorted(k for k, c in n.keycount.items() if c == n.n_obj)
        if req and not in_array:
            s["required"] = req
        if n.n_obj and len(n.props) > 40:
            s["x-dynamic-keys"] = True
    if "array" in n.types:
        s["items"] = emit(n.items, path + "[]", True, depth + 1) if n.items else {}
        if n.items is None: s["x-never-nonempty"] = True
    return s

if __name__ == "__main__":
    root = N()
    files = sys.argv[2:]
    for f in files:
        try: root.add(json.load(open(f)))
        except Exception as e: print("skip", f, e, file=sys.stderr)
    json.dump(emit(root), open(sys.argv[1], "w"), indent=1, sort_keys=False)
    print("reports:", len(files), file=sys.stderr)
