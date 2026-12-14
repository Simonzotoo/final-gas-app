#!/usr/bin/env python3
"""
Train an LPG leak EARLY-WARNING model from the device's own /GasHistory log,
and export it as firmware/gas_logger/lpg_model.h for the ESP32.

Why this model and not an LPG-vs-other classifier: every leak in the log is
LPG, so there is nothing to tell LPG apart from. What the log does hold is
hundreds of leak onsets, so the model learns the rising curve that comes
before the device's alarm, measured against each sensor's own resting level.

  Question the model answers: "Will the alarm trip within ~HORIZON steps?"
  Positive window:  ends while Status is SAFE, and LEAKAGE starts within
                    HORIZON steps after it.
  Negative window:  ends while SAFE, and no LEAKAGE for CLEAR steps after it.
  Windows in between are ambiguous and left out.

Data sources (pick one):
  --json gh.json   /GasHistory export (or whole-DB export)
  --fetch          Pull /GasHistory over REST. Needs env var FIREBASE_URL;
                   if API_KEY, USER_EMAIL and USER_PASSWORD are set it signs
                   in first (needed once the database rules are locked).

The firmware averages LPG_DECIMATE 5 Hz samples into one model step, so a
step is ~3.6 s, close to the log's 3-4 s spacing.

Safety rule: the model can only ADD an early warning. The fixed thresholds
in the firmware stay as the floor.
"""

import argparse
import collections
import datetime as dt
import json
import math
import os
import sys
import urllib.parse
import urllib.request
from pathlib import Path

import numpy as np
from sklearn.linear_model import LogisticRegression
from sklearn.model_selection import GroupKFold, cross_val_predict
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

# These must stay identical to the C code emitted by export_header().
WINDOW = 6              # steps (~21 s)
STEP = 1                # score every step
DECIMATE = 18           # firmware: 5 Hz samples averaged per step (3.6 s)
BASE_ALPHA_UP = 0.01    # baseline rise per step (~6 min): leaks aren't absorbed
BASE_ALPHA_DOWN = 0.1   # baseline fall per step (~35 s): follows recovery
RATIO_K = 20.0
SETTLE = 10             # steps after power-up before the model may score
FEATURES = ["d1_mean", "d2_mean", "d1_slope", "d2_slope",
            "d1_std", "d2_std", "log_ratio"]

HORIZON = 5             # steps ahead that count as "about to alarm" (~18 s)
CLEAR = 12              # steps with no leak for a clean negative (~43 s)
SESSION_GAP_S = 60      # a gap longer than this starts a new session

ROOT = Path(__file__).resolve().parent.parent
HEADER_PATH = ROOT / "firmware" / "gas_logger" / "lpg_model.h"
OUT_DIR = ROOT / "ml" / "out"


# ----------------------------------------------------------------- loading

def load_json(path):
    with open(path) as f:
        tree = json.load(f)
    return tree.get("GasHistory", tree)


def fetch_firebase():
    base = os.environ.get("FIREBASE_URL")
    if not base:
        sys.exit("Set FIREBASE_URL (and API_KEY, USER_EMAIL, USER_PASSWORD "
                 "if the database needs sign-in).")
    url = f"https://{base.removeprefix('https://').rstrip('/')}/GasHistory.json"
    if all(os.environ.get(k) for k in ("API_KEY", "USER_EMAIL", "USER_PASSWORD")):
        sign_in = ("https://identitytoolkit.googleapis.com/v1/"
                   f"accounts:signInWithPassword?key={os.environ['API_KEY']}")
        body = json.dumps({"email": os.environ["USER_EMAIL"],
                           "password": os.environ["USER_PASSWORD"],
                           "returnSecureToken": True}).encode()
        req = urllib.request.Request(sign_in, body, {"Content-Type": "application/json"})
        with urllib.request.urlopen(req) as r:
            url += "?auth=" + urllib.parse.quote(json.load(r)["idToken"])
    with urllib.request.urlopen(url) as r:
        return json.load(r) or {}


def sessions_from_history(tree):
    """Split the log into sessions at gaps > SESSION_GAP_S.

    Returns a list of dicts with t (epoch s), g1, g2, leak arrays.
    Records without a real timestamp or numeric readings are skipped, and
    so are records the app test-wrote (_test).
    """
    rows = []
    for rec in tree.values():
        if not isinstance(rec, dict) or rec.get("_test"):
            continue
        g1, g2 = rec.get("Gas1"), rec.get("Gas2")
        if not isinstance(g1, (int, float)) or not isinstance(g2, (int, float)):
            continue
        try:
            t = dt.datetime.strptime(rec["DateTime"], "%Y-%m-%d %H:%M:%S")
        except (KeyError, TypeError, ValueError):
            continue
        if t.year < 2000:  # clock not synced yet
            continue
        rows.append((t.timestamp(), float(g1), float(g2),
                     str(rec.get("Status", "")).upper() == "LEAKAGE"))
    rows.sort()
    sessions, cur = [], []
    for r in rows:
        if cur and r[0] - cur[-1][0] > SESSION_GAP_S:
            sessions.append(cur)
            cur = []
        cur.append(r)
    if cur:
        sessions.append(cur)
    out = []
    for s in sessions:
        a = np.asarray(s)
        out.append({"t": a[:, 0], "g1": a[:, 1], "g2": a[:, 2],
                    "leak": a[:, 3].astype(bool)})
    return out


# ----------------------------------------------------------------- features

def running_baseline(x):
    """Asymmetric EMA. Mirrors lpg_baseline_update()."""
    b = np.empty_like(x)
    cur = x[0]
    for i, v in enumerate(x):
        cur += (BASE_ALPHA_DOWN if v < cur else BASE_ALPHA_UP) * (v - cur)
        b[i] = cur
    return b


def window_features(w1, w2, b1, b2):
    d1 = w1 - b1
    d2 = w2 - b2
    m1, m2 = d1.mean(), d2.mean()
    return [m1, m2,
            (d1[-1] - d1[0]) / (WINDOW - 1), (d2[-1] - d2[0]) / (WINDOW - 1),
            d1.std(), d2.std(),
            math.log((max(m1, 0.0) + RATIO_K) / (max(m2, 0.0) + RATIO_K))]


def build_dataset(sessions):
    """Windows ending on a SAFE step, labelled by what happens next."""
    X, y, groups, end_t, sess_id, end_idx = [], [], [], [], [], []
    for si, s in enumerate(sessions):
        g1, g2, leak, t = s["g1"], s["g2"], s["leak"], s["t"]
        n = len(g1)
        if n < SETTLE + WINDOW + 1:
            continue
        b1, b2 = running_baseline(g1), running_baseline(g2)
        day = dt.datetime.fromtimestamp(t[0]).strftime("%Y-%m-%d")
        for e in range(SETTLE + WINDOW - 1, n):   # e = index of window's last step
            if leak[e]:
                continue  # the rule is already alarming here
            st = e - WINDOW + 1
            w1, w2 = g1[st:e + 1], g2[st:e + 1]
            if (w1 <= 0).any() or (w2 <= 0).any():
                continue  # a 0 reading means a disconnected sensor
            ahead = leak[e + 1:e + 1 + CLEAR]
            if ahead[:HORIZON].any():
                label = 1
            elif len(ahead) == CLEAR and not ahead.any():
                label = 0
            else:
                continue  # leak arrives later than HORIZON, or session ends
            X.append(window_features(w1, w2, b1[st - 1], b2[st - 1]))
            y.append(label)
            groups.append(day)
            end_t.append(t[e])
            sess_id.append(si)
            end_idx.append(e)
    return (np.asarray(X), np.asarray(y), np.asarray(groups),
            np.asarray(end_t), np.asarray(sess_id), np.asarray(end_idx))


# ----------------------------------------------------------------- evaluation

def onset_report(sessions, sess_id, end_idx, y, pred):
    """Per leak onset: did the model warn before the alarm, and how early?"""
    hit = {(s, e): p for s, e, p in zip(sess_id, end_idx, pred)}
    warned, total, leads = 0, 0, []
    for si, s in enumerate(sessions):
        leak, t = s["leak"], s["t"]
        for k in range(1, len(leak)):
            if not leak[k] or leak[k - 1]:
                continue
            cands = [e for e in range(k - HORIZON, k) if (si, e) in hit]
            if not cands:
                continue  # no scorable window before this onset
            total += 1
            fired = [e for e in cands if hit[(si, e)]]
            if fired:
                warned += 1
                leads.append(t[k] - t[fired[0]])
    return warned, total, leads


def false_warnings_per_hour(sess_id, end_t, y, pred):
    """Warning episodes (rising edges) among clean windows, per clean hour."""
    m = y == 0
    order = np.lexsort((end_t[m], sess_id[m]))
    s, t, p = sess_id[m][order], end_t[m][order], pred[m][order]
    episodes = 0
    for i in range(len(p)):
        new_run = i == 0 or s[i] != s[i - 1] or t[i] - t[i - 1] > SESSION_GAP_S
        if p[i] and (new_run or not p[i - 1]):
            episodes += 1
    gaps = np.diff(t)
    same = (np.diff(s) == 0) & (gaps <= SESSION_GAP_S)
    hours = gaps[same].sum() / 3600.0
    return episodes, hours


def pick_threshold(y, p, max_fpr):
    """Lowest threshold whose clean-window false-warning rate is <= max_fpr."""
    neg = np.sort(p[y == 0])
    k = int(math.ceil((1 - max_fpr) * len(neg))) - 1
    return float(max(neg[min(max(k, 0), len(neg) - 1)], 0.05)) + 1e-6


def drift_report(lines, sessions, g1_thr):
    lines.append(f"\nFixed MQ-6 limit ({g1_thr:g}) vs. clean-air readings, by month:")
    by = collections.defaultdict(list)
    for s in sessions:
        for t, g1, leak in zip(s["t"], s["g1"], s["leak"]):
            if not leak and g1 > 0:
                by[dt.datetime.fromtimestamp(t).strftime("%Y-%m")].append(g1)
    for m, v in sorted(by.items()):
        v = np.asarray(v)
        lines.append(f"  {m}: SAFE readings median {np.median(v):.0f}, "
                     f"{(v > g1_thr).mean() * 100:5.1f}% above {g1_thr:g}")


# ----------------------------------------------------------------- export

def export_header(path, model, threshold, n_onsets, step_s):
    scaler, clf = model.named_steps["standardscaler"], model.named_steps["logisticregression"]
    w = clf.coef_[0] / scaler.scale_
    b = clf.intercept_[0] - np.sum(clf.coef_[0] * scaler.mean_ / scaler.scale_)
    arr = ", ".join(f"{v:.8g}f" for v in w)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"""// Auto-generated by ml/train_leak_warning.py. Do not edit by hand.
// LPG leak early-warning model, trained on the device's /GasHistory log
// ({n_onsets} leak onsets). Output: chance the alarm trips within ~{HORIZON * step_s:.0f} s.
//
// Usage (in sensorTask): average LPG_DECIMATE raw samples into one step, then
//   lpg_baseline_update(&base, g1, g2);
//   once LPG_SETTLE + LPG_WINDOW steps are buffered, every LPG_STEP steps:
//   float p = lpg_probability(win1, win2, base_before_window);
//
// Safety: use p to ADD an early warning. Never use it to suppress the
// fixed-threshold alarm.
#pragma once
#include <math.h>
#include <stdint.h>

#define LPG_MODEL_IS_DEMO 0
#define LPG_MODEL_KIND 2          // 1 = LPG-vs-other classifier, 2 = early warning
#define LPG_WINDOW {WINDOW}
#define LPG_STEP {STEP}
#define LPG_DECIMATE {DECIMATE}
#define LPG_SETTLE {SETTLE}
#define LPG_BASE_ALPHA_UP {BASE_ALPHA_UP}f
#define LPG_BASE_ALPHA_DOWN {BASE_ALPHA_DOWN}f
#define LPG_RATIO_K {RATIO_K}f
#define LPG_N_FEATURES {len(FEATURES)}

// Features: {", ".join(FEATURES)}
static const float LPG_W[LPG_N_FEATURES] = {{{arr}}};
static const float LPG_B = {b:.8g}f;
static const float LPG_THRESHOLD = {threshold:.6g}f;

typedef struct {{ float b1, b2; int init; }} LpgBaseline;

static inline void lpg_baseline_update(LpgBaseline* s, int16_t g1, int16_t g2) {{
  if (!s->init) {{ s->b1 = g1; s->b2 = g2; s->init = 1; return; }}
  s->b1 += ((g1 < s->b1) ? LPG_BASE_ALPHA_DOWN : LPG_BASE_ALPHA_UP) * (g1 - s->b1);
  s->b2 += ((g2 < s->b2) ? LPG_BASE_ALPHA_DOWN : LPG_BASE_ALPHA_UP) * (g2 - s->b2);
}}

static inline float lpg_probability(const int16_t* g1, const int16_t* g2,
                                    float b1, float b2) {{
  float m1 = 0, m2 = 0;
  for (int i = 0; i < LPG_WINDOW; i++) {{ m1 += g1[i] - b1; m2 += g2[i] - b2; }}
  m1 /= LPG_WINDOW; m2 /= LPG_WINDOW;
  float v1 = 0, v2 = 0;
  for (int i = 0; i < LPG_WINDOW; i++) {{
    float a = (g1[i] - b1) - m1, c = (g2[i] - b2) - m2;
    v1 += a * a; v2 += c * c;
  }}
  float f[LPG_N_FEATURES] = {{
    m1, m2,
    (float)(g1[LPG_WINDOW - 1] - g1[0]) / (LPG_WINDOW - 1),
    (float)(g2[LPG_WINDOW - 1] - g2[0]) / (LPG_WINDOW - 1),
    sqrtf(v1 / LPG_WINDOW), sqrtf(v2 / LPG_WINDOW),
    logf((fmaxf(m1, 0) + LPG_RATIO_K) / (fmaxf(m2, 0) + LPG_RATIO_K))
  }};
  float z = LPG_B;
  for (int i = 0; i < LPG_N_FEATURES; i++) z += LPG_W[i] * f[i];
  return 1.0f / (1.0f + expf(-z));
}}
""")
    return w, b


# ----------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--json", help="/GasHistory export")
    src.add_argument("--fetch", action="store_true", help="download /GasHistory")
    ap.add_argument("--max-false-rate", type=float, default=0.01,
                    help="share of clean windows allowed to warn (default 0.01)")
    ap.add_argument("--g1-threshold", type=float, default=300,
                    help="firmware MQ-6 limit, for the drift check")
    ap.add_argument("--no-export", action="store_true",
                    help="report only; don't write lpg_model.h")
    ap.add_argument("--min-warned", type=float, default=0.5,
                    help="export only if at least this share of leaks is warned early (default 0.5)")
    ap.add_argument("--max-false-per-hour", type=float, default=0.5,
                    help="export only if clean-air false warnings/hour stay at or below this (default 0.5)")
    args = ap.parse_args()

    tree = fetch_firebase() if args.fetch else load_json(args.json)
    sessions = sessions_from_history(tree)
    X, y, groups, end_t, sess_id, end_idx = build_dataset(sessions)

    days = np.unique(groups)
    if y.sum() < 30 or len(days) < 5:
        sys.exit(f"Not enough data: {int(y.sum())} pre-leak windows over "
                 f"{len(days)} days. Need at least 30 over 5 days.")

    steps = np.concatenate([np.diff(s["t"]) for s in sessions if len(s["t"]) > 1])
    step_s = float(np.median(steps[steps <= SESSION_GAP_S]))

    lines = ["LPG early-warning model: training report",
             f"Source: /GasHistory, {sum(len(s['t']) for s in sessions)} readings, "
             f"{len(sessions)} sessions over {len(days)} days",
             f"Median step: {step_s:.1f} s   Window: {WINDOW} steps (~{WINDOW * step_s:.0f} s)   "
             f"Horizon: {HORIZON} steps (~{HORIZON * step_s:.0f} s)",
             f"Windows: {len(y)}   pre-leak: {int(y.sum())}   clean: {int((y == 0).sum())}"]

    model = make_pipeline(StandardScaler(),
                          LogisticRegression(class_weight="balanced", max_iter=2000))
    cv = GroupKFold(n_splits=min(5, len(days)))
    p_oof = cross_val_predict(model, X, y, groups=groups, cv=cv,
                              method="predict_proba")[:, 1]
    threshold = pick_threshold(y, p_oof, args.max_false_rate)
    pred = p_oof >= threshold

    tp = int((pred & (y == 1)).sum()); fp = int((pred & (y == 0)).sum())
    warned, total, leads = onset_report(sessions, sess_id, end_idx, y, pred)
    episodes, hours = false_warnings_per_hour(sess_id, end_t, y, pred)

    lines += [f"\nCross-validation: GroupKFold by day ({cv.n_splits} folds). "
              "Every number below is on days the model did not train on.",
              f"Threshold: {threshold:.4f} (clean-window false-warning budget {args.max_false_rate})",
              "\nEvent level (what matters):",
              f"  Leak onsets warned before the alarm: {warned}/{total} "
              f"({warned / max(total, 1) * 100:.0f}%)",
              f"  Warning lead time before the alarm: median "
              f"{np.median(leads) if leads else float('nan'):.0f} s, "
              f"range {min(leads) if leads else 0:.0f}-{max(leads) if leads else 0:.0f} s",
              f"  False early warnings in clean air: {episodes} over {hours:.1f} h "
              f"({episodes / max(hours, 1e-9):.2f} per hour)",
              "  Fixed-threshold rule alone: 0 s warning (it fires at the limit by definition).",
              "\nWindow level:",
              f"  Pre-leak windows flagged: {tp}/{int(y.sum())} ({tp / y.sum() * 100:.0f}%)",
              f"  Clean windows flagged:    {fp}/{int((y == 0).sum())} "
              f"({fp / (y == 0).sum() * 100:.1f}%)"]

    drift_report(lines, sessions, args.g1_threshold)

    # Quality gate: a gas alarm that cries wolf gets ignored or unplugged.
    warned_share = warned / max(total, 1)
    false_rate = episodes / max(hours, 1e-9)
    good_enough = (warned_share >= args.min_warned
                   and false_rate <= args.max_false_per_hour)
    if not good_enough and not args.no_export:
        lines.append(f"\nNOT EXPORTED: needs >= {args.min_warned:.0%} of leaks warned and "
                     f"<= {args.max_false_per_hour} false warnings/hour; got "
                     f"{warned_share:.0%} and {false_rate:.2f}/hour. The firmware keeps "
                     "running on the fixed thresholds alone.")
        args.no_export = True

    model.fit(X, y)
    if args.no_export:
        w, b = (model.named_steps["logisticregression"].coef_[0]
                / model.named_steps["standardscaler"].scale_), None
    else:
        w, b = export_header(HEADER_PATH, model, threshold, total, step_s)
        p_c = 1 / (1 + np.exp(-(X @ w + b)))
        max_err = np.abs(p_c - model.predict_proba(X)[:, 1]).max()
        assert max_err < 1e-6, f"Exported weights mismatch sklearn (max err {max_err})"

    lines.append("\nFeature weights (per raw unit):")
    lines += [f"  {n:<10} {v:+.5f}" for n, v in zip(FEATURES, w)]
    if not args.no_export:
        lines.append(f"\nExported: {HEADER_PATH}")
    text = "\n".join(lines)
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    (OUT_DIR / "report_warning.txt").write_text(text + "\n")
    print(text)


if __name__ == "__main__":
    main()
