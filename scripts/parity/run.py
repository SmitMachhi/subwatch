"""Differential parity runner comparing Node and Zig subwatch JSON output."""

import concurrent.futures
import datetime
import json
import os
import subprocess
import sys

from due_norm import normalize_zig_due

EDGE_DATES = sorted({
    "2026-01-02", "2026-01-03", "2026-01-04", "2026-01-05",
    "2026-01-28", "2026-01-29", "2026-01-30", "2026-01-31",
    "2026-02-27", "2026-02-28", "2026-03-01", "2026-03-02",
    "2026-03-30", "2026-03-31", "2026-04-29", "2026-04-30",
    "2026-06-14", "2026-06-15", "2026-06-16",
    "2026-12-30", "2026-12-31", "2027-01-01",
    "2027-02-27", "2027-02-28", "2027-03-01", "2027-03-02",
    "2027-05-29", "2027-05-30", "2027-05-31",
    "2027-08-27", "2027-08-28", "2027-11-25", "2027-11-26",
    "2027-12-31", "2028-01-01",
    "2028-02-27", "2028-02-28", "2028-02-29", "2028-03-01", "2028-03-02",
    "2028-04-29", "2028-04-30", "2028-12-30", "2028-12-31",
})


def load_data_accounts(path):
    with open(path, "r", encoding="utf-8") as f:
        rows = json.load(f)
    return {
        (r.get("account") or "").strip().lower()
        for r in rows
        if (r.get("account") or "").strip()
    }


def canonical_num(val):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return val
    return round(float(val), 6)


def canonicalize(obj):
    if isinstance(obj, dict):
        return {k: canonicalize(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [canonicalize(x) for x in obj]
    return canonical_num(obj)


def normalize_list(obj, data_accounts):
    """Strip zero-value subtotal entries that Node adds from its hardcoded list."""
    out = dict(obj)
    removed = 0
    if isinstance(out.get("subtotals"), list):
        kept = []
        for s in out["subtotals"]:
            acct = s.get("account")
            is_zero = canonical_num(s.get("remainingTotal")) == 0 and canonical_num(s.get("total")) == 0
            if acct is not None and acct.strip().lower() not in data_accounts and is_zero:
                removed += 1
                continue
            kept.append(s)
        out["subtotals"] = kept
    return out, removed


def run_pair(node_bin, zig_bin, zig_env, args, path):
    full_args = list(args) + ["-data", path]
    rn = subprocess.run([node_bin] + full_args, capture_output=True, text=True)
    rz = subprocess.run([zig_bin] + full_args, capture_output=True, text=True, env=zig_env)
    return rn, rz


def check_due(node_bin, zig_bin, zig_env, workers, target_path, dates, label):
    mismatches = []
    exact_text_diffs = 0

    def task(d):
        rn, rz = run_pair(node_bin, zig_bin, zig_env, ["-due", "-date", d, "-json"], target_path)
        if rn.returncode != 0 or rz.returncode != 0:
            return (d, False, f"exit node={rn.returncode} ({rn.stderr.strip()}) zig={rz.returncode} ({rz.stderr.strip()})", False)
        exact = rn.stdout == rz.stdout
        try:
            jn = json.loads(rn.stdout)
            jz = json.loads(rz.stdout)
        except json.JSONDecodeError as e:
            return (d, False, f"json decode error: {e}", exact)
        try:
            jz_norm = normalize_zig_due(jz, d)
        except ValueError as e:
            return (d, False, f"invalid zig due shape: {e}", exact)
        if canonicalize(jn) != canonicalize(jz_norm):
            return (d, False, f"node={jn} zig={jz_norm}", exact)
        return (d, True, "", exact)

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for d, ok, msg, exact in ex.map(task, dates):
            if not ok:
                mismatches.append((d, msg))
            elif not exact:
                exact_text_diffs += 1

    print(f"[{label}] -due: {len(dates)} checked, {len(mismatches)} mismatch(es), {exact_text_diffs} raw-text-only diff(s)")
    for d, msg in mismatches[:5]:
        print(f"  MISMATCH {label} -due {d}: {msg}")
    return len(mismatches)


def check_list(node_bin, zig_bin, zig_env, workers, target_path, months, label):
    data_accounts = load_data_accounts(target_path)
    mismatches = []
    exact_text_diffs = 0
    total_norm_subtotals = 0
    today_mismatch_count = 0

    def task(m):
        rn, rz = run_pair(node_bin, zig_bin, zig_env, ["-list", "-month", m, "-json"], target_path)
        if rn.returncode != 0 or rz.returncode != 0:
            return (m, False, f"exit node={rn.returncode} ({rn.stderr.strip()}) zig={rz.returncode} ({rz.stderr.strip()})", False, 0, False)
        exact = rn.stdout == rz.stdout
        try:
            jn = json.loads(rn.stdout)
            jz = json.loads(rz.stdout)
        except json.JSONDecodeError as e:
            return (m, False, f"json decode error: {e}", exact, 0, False)
        today_diff = jn.get("today") != jz.get("today")
        norm_n, removed = normalize_list(jn, data_accounts)
        if canonicalize(norm_n) != canonicalize(jz):
            return (m, False, f"node_today={jn.get('today')} zig_today={jz.get('today')} node={norm_n} zig={jz}", exact, removed, today_diff)
        return (m, True, "", exact, removed, today_diff)

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for m, ok, msg, exact, removed, today_diff in ex.map(task, months):
            total_norm_subtotals += removed
            today_mismatch_count += int(today_diff)
            if not ok:
                mismatches.append((m, msg))
            elif not exact:
                exact_text_diffs += 1

    notes = []
    if total_norm_subtotals:
        notes.append(f"normalized {total_norm_subtotals} extra zero-value Node known-account subtotal row(s) not present in data file")
    if today_mismatch_count:
        notes.append(f"{today_mismatch_count} month(s) had different 'today' values")
    note_str = f" ({'; '.join(notes)})" if notes else ""
    print(f"[{label}] -list: {len(months)} checked, {len(mismatches)} mismatch(es), {exact_text_diffs} raw-text-only diff(s){note_str}")
    for m, msg in mismatches[:5]:
        print(f"  MISMATCH {label} -list {m}: {msg}")
    return len(mismatches)


def build_dates(start_year, end_year):
    cur = datetime.date(start_year, 1, 1)
    end = datetime.date(end_year, 12, 31)
    out = []
    while cur <= end:
        out.append(cur.isoformat())
        cur += datetime.timedelta(days=1)
    return out


def main(argv):
    node_bin, zig_bin, data_path, edge_path, workers_str, zig_tz = argv[1:7]
    workers = max(1, int(workers_str))
    zig_env = os.environ.copy()
    if zig_tz:
        zig_env["TZ"] = zig_tz

    all_dates = build_dates(2026, 2028)
    all_months = [f"{y:04d}-{m:02d}" for y in range(2026, 2029) for m in range(1, 13)]

    print(f"Parity check: workers={workers}, dates={len(all_dates)}, months={len(all_months)}, edge_dates={len(EDGE_DATES)}")
    total_mismatches = 0
    total_mismatches += check_due(node_bin, zig_bin, zig_env, workers, data_path, all_dates, "data")
    total_mismatches += check_list(node_bin, zig_bin, zig_env, workers, data_path, all_months, "data")
    total_mismatches += check_due(node_bin, zig_bin, zig_env, workers, edge_path, EDGE_DATES, "edge")
    total_mismatches += check_list(node_bin, zig_bin, zig_env, workers, edge_path, all_months, "edge")

    if total_mismatches > 0:
        print(f"FAIL: {total_mismatches} total mismatch(es).")
        return 1
    print("PASS: 0 structural mismatches across all suites.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
