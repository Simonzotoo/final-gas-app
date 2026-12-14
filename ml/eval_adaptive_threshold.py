#!/usr/bin/env python3
"""
Compare the fixed MQ-6 limit with a drift-compensated (resting-level) alarm
on the device's /GasHistory log.

Adaptive rule (what the firmware would run):
    alarm = G1 > G1_ABS  or  G2 > G2_ABS  or  (G1 - rest1) > DELTA

rest1 is the MQ-6's resting level: an asymmetric moving average that rises
slowly (tau_up) to follow ageing drift, falls quickly (tau_down) when the air
clears, and is frozen while the alarm sounds so a leak can't raise it. The
fixed limits stay as a backstop, so the adaptive rule can only add alarms.

Honest test: settings are chosen on the TUNE months, then scored once on the
TEST months they never saw.

Usage:
    python ml/eval_adaptive_threshold.py --json gh.json
"""

import argparse
import datetime as dt
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from train_leak_warning import sessions_from_history  # noqa: E402

G1_ABS = 300
G2_ABS = 2750
TUNE = ("2026-02-01", "2026-10-01")   # [start, end)
TEST = ("2026-10-01", "2027-01-01")


def rest_level(t, g1, alarm_fixed, delta, tau_up, tau_down):
    """Run the resting level and the adaptive alarm through one session."""
    rest = g1[0]
    alarm = np.zeros(len(g1), bool)
    for i in range(len(g1)):
        alarm[i] = alarm_fixed[i] or (g1[i] - rest > delta)
        if i + 1 < len(g1) and not alarm[i]:
            dt_s = min(t[i + 1] - t[i], 60.0)
            tau = tau_down if g1[i] < rest else tau_up
            rest += min(dt_s / tau, 1.0) * (g1[i] - rest)
    return alarm


def evaluate(sessions, delta, tau_up, tau_down, adaptive=True):
    """Leak events caught, and clean-air false alarms (share and per hour)."""
    events = caught = 0
    clean_n = clean_flagged = 0
    fa_episodes = 0
    clean_s = 0.0
    for s in sessions:
        t, g1, g2, leak = s["t"], s["g1"], s["g2"], s["leak"]
        fixed = (g1 > G1_ABS) | (g2 > G2_ABS)
        alarm = rest_level(t, g1, fixed, delta, tau_up, tau_down) if adaptive else fixed
        i = 0
        while i < len(leak):
            if leak[i]:
                j = i
                while j < len(leak) and leak[j]:
                    j += 1
                events += 1
                caught += bool(alarm[i:j].any())
                i = j
            else:
                i += 1
        clean = ~leak
        clean_n += clean.sum()
        clean_flagged += (alarm & clean).sum()
        fa = alarm & clean
        fa_episodes += int(fa[0]) + int(((fa[1:]) & ~fa[:-1]).sum())
        gaps = np.minimum(np.diff(t), 60.0)
        clean_s += gaps[clean[:-1]].sum()
    hours = clean_s / 3600
    return {"events": events, "caught": caught,
            "fa_share": clean_flagged / max(clean_n, 1),
            "fa_per_hour": fa_episodes / max(hours, 1e-9), "hours": hours}


def in_range(sessions, rng):
    a, b = (dt.datetime.fromisoformat(x).timestamp() for x in rng)
    return [s for s in sessions if a <= s["t"][0] < b]


def fmt(r):
    return (f"leaks caught {r['caught']}/{r['events']}, clean-air false alarms "
            f"{r['fa_share'] * 100:.1f}% of readings ({r['fa_per_hour']:.1f}/hour)")


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json", required=True, help="/GasHistory export")
    ap.add_argument("--max-fa-per-hour", type=float, default=1.0,
                    help="false-alarm budget used when choosing settings (default 1.0)")
    args = ap.parse_args()

    with open(args.json) as f:
        tree = json.load(f)
    sessions = sessions_from_history(tree.get("GasHistory", tree))
    tune, test = in_range(sessions, TUNE), in_range(sessions, TEST)

    grid = []
    for delta in range(20, 161, 10):
        for tau_up in (600, 1800, 3600, 7200):
            for tau_down in (30, 120, 600):
                r = evaluate(tune, delta, tau_up, tau_down)
                grid.append((delta, tau_up, tau_down, r))
    ok = [g for g in grid if g[3]["fa_per_hour"] <= args.max_fa_per_hour]
    if not ok:
        sys.exit("No setting met the false-alarm budget on the tuning months.")
    # Most leaks caught; ties go to fewer false alarms, then the larger delta.
    delta, tau_up, tau_down, r_tune = max(
        ok, key=lambda g: (g[3]["caught"], -g[3]["fa_per_hour"], g[0]))

    lines = ["Adaptive (resting-level) MQ-6 alarm vs fixed limit",
             f"Fixed backstop: G1 > {G1_ABS} or G2 > {G2_ABS}",
             f"Chosen on {TUNE[0]}..{TUNE[1]} (false-alarm budget "
             f"{args.max_fa_per_hour}/hour): delta={delta}, "
             f"rest rises over {tau_up // 60} min, falls over {tau_down} s",
             f"  tuning months:  {fmt(r_tune)}",
             f"\nUnseen test months {TEST[0]}..{TEST[1]}:",
             f"  Fixed limit only (G1>{G1_ABS}): {fmt(evaluate(test, 0, 1, 1, adaptive=False))}",
             f"  Adaptive + fixed backstop:   {fmt(evaluate(test, delta, tau_up, tau_down))}",
             "\nNeighbouring deltas on the test months (same time constants):"]
    for d in sorted({max(20, delta - 30), delta - 10, delta, delta + 10, delta + 30}):
        lines.append(f"  delta {d:>3}: {fmt(evaluate(test, d, tau_up, tau_down))}")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
