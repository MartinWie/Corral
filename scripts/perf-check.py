#!/usr/bin/env python3
"""Checks real-app bench results (CORRAL_BENCH json) against scripts/perf-budgets.json and the last
release's numbers. With several runs, a budget with "max" takes each metric's best real value (noise
only ever makes a run worse); "equals" must hold in every run (an intermittent loop is a failure).
A negative value is a measurement that failed (the bench records -1), never a good one. Exit 1 on
any failure.

  perf-check.py RUN.json [RUN2.json…] [--baseline FILE] [--save FILE] [--reference RUN.json]

--save writes the passing values (the next release's baseline once this one ships).
--reference adds a column: the last release benched just now (machine state vs regression).
"""
import json, os, sys

# Regression against the last release: value <= baseline * growth + slack. CPU has only its absolute
# budget (a 0.06% vs 0.5% idle reading is run-to-run noise); memory is steady, timings are not. A budget can
# have its own slack.
REGRESSION = {"ms": (1.5, 2.0), "MB": (1.15, 5.0)}

def main():
    args = sys.argv[1:]
    def option(flag):
        if flag not in args:
            return None
        i = args.index(flag)
        value = args[i + 1]
        del args[i:i + 2]
        return value
    baseline_path, save_path, reference_path = option("--baseline"), option("--save"), option("--reference")
    reference = {m["name"]: m for m in json.load(open(reference_path))} if reference_path else {}
    runs = [{m["name"]: m for m in json.load(open(p))} for p in args]
    if not runs:
        sys.exit(__doc__)
    budgets = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "perf-budgets.json")))
    baseline = {}
    if baseline_path and os.path.exists(baseline_path):
        baseline = json.load(open(baseline_path))

    failures, best, rows = [], {}, []
    for name, b in budgets.items():
        if name.startswith("_"):
            continue
        present = [r[name] for r in runs if name in r and r[name].get("samples")]
        if len(present) < len(runs):
            failures.append(f"{name}: missing or empty in {len(runs) - len(present)} run(s)")
            rows.append((name, "missing", "", "", "", "FAIL"))
            continue
        values = [m[b["stat"]] for m in present]
        unit = present[0]["unit"]
        base = baseline.get(name)
        if "equals" in b and b.get("runs") == "any":
            # Depends on the user's own shell setup and its timing: a regression fails every run.
            value = b["equals"] if b["equals"] in values else values[0]
            ok, limit = value == b["equals"], f"= {b['equals']:g} (any run)"
        elif "equals" in b:
            value = next((v for v in values if v != b["equals"]), b["equals"])
            ok, limit = value == b["equals"], f"= {b['equals']:g} (every run)"
        elif "min" in b:
            value = max(values)
            ok, limit = value >= b["min"], f">= {b['min']:g}"
        else:
            real = [v for v in values if v >= 0]
            value = min(real) if real else min(values)
            ok, limit = bool(real) and value <= b["max"], f"<= {b['max']:g}"
            if ok and base is not None and base >= 0 and unit in REGRESSION:
                growth, slack = REGRESSION[unit]
                allowed = base * growth + b.get("slack", slack)
                if value > allowed:
                    ok = False
                    limit += f", <= {allowed:.4g} (last release {base:.4g})"
        if ok:
            best[name] = value
        else:
            failures.append(f"{name}: {value:.4g} {unit}, wanted {limit}")
        ref = reference.get(name)
        ref = f"{ref[b['stat']]:.4g}" if ref and ref.get("samples") else "-"
        rows.append((name, f"{value:.4g} {unit}", limit, f"{base:.4g}" if base is not None else "-", ref, "ok" if ok else "FAIL"))

    width = max(len(r[0]) for r in rows)
    now = f"  {'last now':>8}" if reference_path else ""
    print(f"{'metric':{width}}  {'value':>14}  {'budget':<26}  {'last':>8}{now}")
    for name, value, limit, base, ref, status in rows:
        now = f"  {ref:>8}" if reference_path else ""
        print(f"{name:{width}}  {value:>14}  {limit:<26}  {base:>8}{now}  {status}")
    if failures:
        sys.stdout.flush()  # the table first, then the failures (release.sh shows the log's last table)
        print("\nPerformance check failed:\n  " + "\n  ".join(failures), file=sys.stderr)
        sys.exit(1)
    if save_path:
        with open(save_path, "w") as f:
            json.dump(best, f, indent=2, sort_keys=True)

main()
