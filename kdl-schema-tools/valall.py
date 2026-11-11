#!/usr/bin/env python3
"""Validate many reports against a schema: valall.py SCHEMA REPORT... [--inject].
--inject sets schemaVersion on each report first (for reports written before 2.8.0)."""
import json, sys, glob, collections
from jsonschema import Draft202012Validator
schema = json.load(open(sys.argv[1]))
inject = "--inject" in sys.argv
files = [a for a in sys.argv[2:] if not a.startswith("--")]
Draft202012Validator.check_schema(schema)
v = Draft202012Validator(schema)
sv = schema["properties"]["schemaVersion"]["const"]
bad = 0
agg = collections.Counter()
for f in files:
    d = json.load(open(f))
    if inject: d["schemaVersion"] = sv
    errs = list(v.iter_errors(d))
    if errs:
        bad += 1
        for e in errs[:6]:
            agg[("/" + "/".join(str(p) for p in e.absolute_path if not isinstance(p, int)), e.message[:140])] += 1
        print("FAIL", f, len(errs))
print("reports=%d failing=%d" % (len(files), bad))
for (p, m), n in agg.most_common(60):
    print(n, p, "::", m)
