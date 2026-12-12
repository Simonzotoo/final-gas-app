#!/usr/bin/env python3
"""
Train an LPG-vs-everything-else classifier from labelled sessions recorded by
firmware/gas_logger, and export it as a C header the ESP32 can run.

Data sources (pick one):
  --json export.json   Firebase console export (whole DB or just /TrainingData)
  --fetch              Pull /TrainingData via REST. Needs env vars:
                       FIREBASE_URL, API_KEY, USER_EMAIL, USER_PASSWORD
  --demo               Synthetic data, ONLY to smoke-test this script.
                       Never ships to firmware (written to ml/out/demo/).

Pipeline:
  1. Rebuild each session's 5 Hz sample stream from uploaded batches.
  2. Track a slow per-sensor baseline (same algorithm as the C export).
  3. Slide a 2 s window (10 samples, 1 s step) and compute 7 features.
  4. Windows with no excursion above baseline are relabelled "clean".
  5. Logistic regression, evaluated with session-grouped cross-validation
     (windows from one session never appear in both train and test).
  6. Choose the decision threshold that keeps LPG recall >= --target-recall.
  7. Compare against the fixed-threshold rule and export lpg_model.h.

Safety rule: the exported model is meant to ADD sensitivity or annotate
alerts. The firmware's fixed thresholds stay as the floor.
"""

import argparse
import json
import math
import os
import sys
import urllib.parse
import urllib.request
from pathlib import Path

import numpy as np
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import confusion_matrix
from sklearn.model_selection import GroupKFold, LeaveOneGroupOut, cross_val_predict
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

# These must stay identical to the C code emitted by export_header().
WINDOW = 10          # samples (2 s at 5 Hz)
STEP = 5             # samples (1 s)
BASE_ALPHA_UP = 0.002   # baseline rise rate per sample (~100 s): slow, so leaks aren't absorbed
BASE_ALPHA_DOWN = 0.05  # baseline fall rate per sample (~4 s): follows drops without chasing noise
RATIO_K = 20.0          # damping in log_ratio so noise near zero doesn't swing it
SETTLE = 20          # samples skipped at session start for baseline to settle
FEATURES = ["d1_mean", "d2_mean", "d1_slope", "d2_slope",
            "d1_std", "d2_std", "log_ratio"]

ROOT = Path(__file__).resolve().parent.parent
HEADER_PATH = ROOT / "firmware" / "gas_logger" / "lpg_model.h"
OUT_DIR = ROOT / "ml" / "out"


# ----------------------------------------------------------------- loading

def load_json(path):
    with open(path) as f:
        tree = json.load(f)
    return tree.get("TrainingData", tree)


def fetch_firebase():
    need = ["FIREBASE_URL", "API_KEY", "USER_EMAIL", "USER_PASSWORD"]
    missing = [k for k in need if not os.environ.get(k)]
    if missing:
        sys.exit(f"Missing env vars: {', '.join(missing)}")
    sign_in = ("https://identitytoolkit.googleapis.com/v1/"
               f"accounts:signInWithPassword?key={os.environ['API_KEY']}")
    body = json.dumps({"email": os.environ["USER_EMAIL"],
                       "password": os.environ["USER_PASSWORD"],
                       "returnSecureToken": True}).encode()
    req = urllib.request.Request(sign_in, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req) as r:
        token = json.load(r)["idToken"]
    url = (f"https://{os.environ['FIREBASE_URL'].removeprefix('https://').rstrip('/')}"
           f"/TrainingData.json?auth={urllib.parse.quote(token)}")
    with urllib.request.urlopen(url) as r:
        return json.load(r) or {}


def sessions_from_tree(tree):
    """Return list of (session_key, label, g1[], g2[])."""
    sessions = []
    for key, pushes in tree.items():
        if not isinstance(pushes, dict):
            continue
        batches = [b for b in pushes.values() if isinstance(b, dict) and b.get("ms")]
        if not batches:
            continue
        batches.sort(key=lambda b: b["ms"][0])
        ms, g1, g2 = [], [], []
        for b in batches:
            ms += b["ms"]; g1 += b["g1"]; g2 += b["g2"]
        order = np.argsort(ms, kind="stable")
        label = batches[0].get("label") or key.rsplit("_", 1)[0]
        sessions.append((key, label.strip().lower(),
                         np.asarray(g1, float)[order], np.asarray(g2, float)[order]))
    return sessions


def demo_sessions(seed=0):
    """Synthetic sensor traces with plausible shapes. For testing code only."""
    rng = np.random.default_rng(seed)
    out = []
    # (label, peak MQ-6 excursion, peak MQ-2 excursion, decay samples)
    kinds = {"clean": (0, 0, 1), "lpg": (180, 700, 120), "cooking": (25, 600, 60),
             "aerosol": (60, 900, 25), "alcohol": (40, 500, 40), "ac_on": (0, 0, 1)}
    for label, (p1, p2, decay) in kinds.items():
        for rep in range(6):
            n = 600
            t = np.arange(n)
            b1 = 80 + rng.normal(0, 5); b2 = 1500 + rng.normal(0, 60)
            drift = (t / n) * (150 if label == "ac_on" else 20)
            g1 = b1 + rng.normal(0, 3, n)
            g2 = b2 + drift + rng.normal(0, 15, n)
            if p1 or p2:
                start = 150 + rng.integers(0, 50)
                k = rng.uniform(0.6, 1.4)
                env = np.where(t >= start,
                               1 - np.exp(-(t - start) / 15.0), 0) * \
                      np.where(t >= start + 200, np.exp(-(t - start - 200) / decay), 1)
                g1 += k * p1 * env
                g2 += k * p2 * env
            out.append((f"{label}_demo{rep}", label,
                        np.clip(g1, 0, 4095), np.clip(g2, 0, 4095)))
    return out


# ----------------------------------------------------------------- features

def running_baseline(x):
    """Asymmetric EMA: falls moderately, rises slowly. Mirrors lpg_baseline_update()."""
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


def build_dataset(sessions, activity, g1_thr, g2_thr):
    X, labels, groups, rule = [], [], [], []
    for key, label, g1, g2 in sessions:
        if len(g1) < SETTLE + WINDOW:
            print(f"  skip {key}: only {len(g1)} samples")
            continue
        b1, b2 = running_baseline(g1), running_baseline(g2)
        for s in range(SETTLE, len(g1) - WINDOW + 1, STEP):
            w1, w2 = g1[s:s + WINDOW], g2[s:s + WINDOW]
            f = window_features(w1, w2, b1[s - 1], b2[s - 1])
            active = f[0] > activity or f[1] > activity
            X.append(f)
            labels.append(label if active else "clean")
            groups.append(key)
            rule.append(bool((w1 > g1_thr).any() or (w2 > g2_thr).any()))
    return (np.asarray(X), np.asarray(labels), np.asarray(groups), np.asarray(rule))


# ----------------------------------------------------------------- training

def pick_threshold(y, p, target_recall):
    """Highest threshold whose LPG recall still meets the target."""
    pos = np.sort(p[y == 1])
    if len(pos) == 0:
        return 0.5
    k = int(math.floor((1 - target_recall) * len(pos)))
    return float(min(pos[k], 0.5))


def report(lines, name, y, pred, labels):
    tn, fp, fn, tp = confusion_matrix(y, pred, labels=[0, 1]).ravel()
    recall = tp / (tp + fn) if tp + fn else float("nan")
    fpr = fp / (fp + tn) if fp + tn else float("nan")
    lines.append(f"\n{name}")
    lines.append(f"  LPG recall (higher = fewer missed leaks): {recall:.3f}  ({fn} missed of {tp + fn})")
    lines.append(f"  False-alarm rate on non-LPG windows:      {fpr:.3f}  ({fp} of {fp + tn})")
    for lab in sorted(set(labels) - {"lpg"}):
        m = labels == lab
        lines.append(f"    {lab:<10} windows flagged as LPG: {pred[m].mean():.3f}  (n={m.sum()})")


def report_events(lines, name, labels, groups, pred):
    """Per LPG session: was the leak caught, and how many seconds after it began?"""
    caught, delays = 0, []
    sessions = sorted({g for g, l in zip(groups, labels) if l == "lpg"})
    for g in sessions:
        idx = np.where((groups == g) & (labels == "lpg"))[0]
        hits = np.where(pred[idx])[0]
        if len(hits):
            caught += 1
            delays.append(hits[0] * STEP / 5.0)  # windows -> seconds at 5 Hz
    med = f"{np.median(delays):.1f} s" if delays else "n/a"
    lines.append(f"  {name}: leaks caught {caught}/{len(sessions)}, "
                 f"median delay after gas onset {med}")


def export_header(path, model, threshold, demo):
    scaler, clf = model.named_steps["standardscaler"], model.named_steps["logisticregression"]
    w = clf.coef_[0] / scaler.scale_
    b = clf.intercept_[0] - np.sum(clf.coef_[0] * scaler.mean_ / scaler.scale_)
    arr = ", ".join(f"{v:.8g}f" for v in w)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"""// Auto-generated by ml/train_lpg_model.py. Do not edit by hand.
// {"SYNTHETIC DEMO MODEL. DO NOT FLASH." if demo else "Trained on recorded /TrainingData sessions."}
//
// Usage (in sensorTask, every sample):
//   lpg_baseline_update(&base, g1, g2);           // after reading sensors
//   every LPG_STEP samples, once LPG_WINDOW samples are buffered:
//   float p = lpg_probability(win1, win2, base_before_window);
//
// Safety: use p to ADD sensitivity or label alerts. Never use it to suppress
// the fixed-threshold alarm.
#pragma once
#include <math.h>
#include <stdint.h>

#define LPG_MODEL_IS_DEMO {1 if demo else 0}
#define LPG_WINDOW {WINDOW}
#define LPG_STEP {STEP}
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
    src.add_argument("--json", help="Firebase JSON export")
    src.add_argument("--fetch", action="store_true", help="download /TrainingData")
    src.add_argument("--demo", action="store_true", help="synthetic data, test only")
    ap.add_argument("--activity", type=float, default=30,
                    help="raw-count rise above baseline that counts as an event (default 30)")
    ap.add_argument("--target-recall", type=float, default=0.95,
                    help="window-level LPG recall to keep (event-level is reported separately)")
    ap.add_argument("--g1-threshold", type=float, default=150,
                    help="firmware MQ-6 threshold, for the rule comparison")
    ap.add_argument("--g2-threshold", type=float, default=2750,
                    help="firmware MQ-2 threshold, for the rule comparison")
    args = ap.parse_args()

    if args.demo:
        sessions = demo_sessions()
    elif args.fetch:
        sessions = sessions_from_tree(fetch_firebase())
    else:
        sessions = sessions_from_tree(load_json(args.json))

    out_dir = OUT_DIR / "demo" if args.demo else OUT_DIR
    header = out_dir / "lpg_model.h" if args.demo else HEADER_PATH
    out_dir.mkdir(parents=True, exist_ok=True)

    print(f"Loaded {len(sessions)} sessions")
    X, labels, groups, rule = build_dataset(sessions, args.activity,
                                            args.g1_threshold, args.g2_threshold)
    y = (labels == "lpg").astype(int)

    n_lpg_sessions = len({g for g, l in zip(groups, labels) if l == "lpg"})
    n_sessions = len(set(groups))
    if n_lpg_sessions < 3 or n_sessions - n_lpg_sessions < 3:
        sys.exit(f"Not enough data: {n_lpg_sessions} LPG sessions, "
                 f"{n_sessions} total. Record at least 3 LPG and 3 non-LPG sessions.")

    lines = ["LPG classifier training report",
             "SYNTHETIC DEMO DATA: results mean nothing about the real sensors."
             if args.demo else "Source: recorded sessions",
             f"Sessions: {n_sessions}   Windows: {len(y)}   LPG windows: {y.sum()}",
             "Windows per label: " + ", ".join(
                 f"{l}={c}" for l, c in zip(*np.unique(labels, return_counts=True)))]

    model = make_pipeline(StandardScaler(),
                          LogisticRegression(class_weight="balanced", max_iter=2000))
    cv = LeaveOneGroupOut() if n_sessions <= 20 else GroupKFold(n_splits=5)
    p_oof = cross_val_predict(model, X, y, groups=groups, cv=cv,
                              method="predict_proba")[:, 1]
    threshold = pick_threshold(y, p_oof, args.target_recall)

    lines.append(f"\nCross-validation: {type(cv).__name__} by session (no leakage between train/test)")
    lines.append(f"Chosen threshold: {threshold:.4f} (target LPG recall {args.target_recall})")
    report(lines, "Fixed-threshold rule (current firmware)", y, rule.astype(int), labels)
    report(lines, "ML model (held-out sessions)", y, (p_oof >= threshold).astype(int), labels)
    combined = rule | (p_oof >= threshold)
    report(lines, "Rule OR model (recommended deployment)", y, combined.astype(int), labels)
    lines.append("\nEvent level (what matters for safety):")
    report_events(lines, "Rule only     ", labels, groups, rule)
    report_events(lines, "Model only    ", labels, groups, p_oof >= threshold)
    report_events(lines, "Rule OR model ", labels, groups, combined)

    model.fit(X, y)
    w, b = export_header(header, model, threshold, args.demo)

    # Check the folded C weights reproduce sklearn exactly.
    p_c = 1 / (1 + np.exp(-(X @ w + b)))
    max_err = np.abs(p_c - model.predict_proba(X)[:, 1]).max()
    assert max_err < 1e-6, f"Exported weights mismatch sklearn (max err {max_err})"

    lines.append("\nFeature weights (per raw unit):")
    lines += [f"  {n:<10} {v:+.5f}" for n, v in zip(FEATURES, w)]
    lines.append(f"\nExported: {header}")
    text = "\n".join(lines)
    (out_dir / "report.txt").write_text(text + "\n")
    print(text)


if __name__ == "__main__":
    main()
