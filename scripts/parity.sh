#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

NODE_BIN="${NODE_BIN:-/workspace/subwatch/bin/subwatch}"
ZIG_BIN="${ZIG_BIN:-$REPO_ROOT/zig-out/bin/subwatch}"
DATA_SRC="$REPO_ROOT/examples/subscriptions.example.json"
WORKERS="${PARITY_WORKERS:-$(nproc 2>/dev/null || echo 4)}"
ZIG_TZ="${ZIG_TZ:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --real-data)
      if [[ $# -lt 2 ]]; then
        echo "Error: --real-data requires a file path." >&2
        exit 1
      fi
      DATA_SRC="$2"
      shift 2
      ;;
    --node)
      NODE_BIN="$2"
      shift 2
      ;;
    --zig)
      ZIG_BIN="$2"
      shift 2
      ;;
    --workers)
      WORKERS="$2"
      shift 2
      ;;
    --tz)
      ZIG_TZ="$2"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/parity.sh [options] [data-file]

Options:
  --real-data <path>  Path to subscriptions.json to compare (copied to /tmp).
  --node <path>       Node subwatch binary (default: /workspace/subwatch/bin/subwatch).
  --zig <path>        Zig subwatch binary (default: ./zig-out/bin/subwatch).
  --workers <n>       Parallel worker count (default: nproc).
  --tz <iana>         Optional TZ env override passed to Zig binary.
EOF
      exit 0
      ;;
    *)
      DATA_SRC="$1"
      shift
      ;;
  esac
done

if [[ ! -x "$NODE_BIN" ]]; then
  echo "Error: Node binary not executable: $NODE_BIN" >&2
  exit 1
fi
if [[ ! -x "$ZIG_BIN" ]]; then
  echo "Error: Zig binary not executable: $ZIG_BIN" >&2
  exit 1
fi
if [[ ! -f "$DATA_SRC" ]]; then
  echo "Error: Data file not found: $DATA_SRC" >&2
  exit 1
fi

TMPDIR_ROOT="$(mktemp -d /tmp/subwatch-parity.XXXXXX)"
cleanup() {
  rm -rf "$TMPDIR_ROOT"
}
trap cleanup EXIT

cp "$DATA_SRC" "$TMPDIR_ROOT/subscriptions.json"
SRC_DIR="$(cd "$(dirname "$DATA_SRC")" && pwd)"
if [[ -d "$SRC_DIR/icons" ]]; then
  cp -r "$SRC_DIR/icons" "$TMPDIR_ROOT/icons"
fi

# Generate synthetic edge-case dataset in temp dir.
cat > "$TMPDIR_ROOT/edge.json" <<'EOF'
[
  {
    "id": "m-day-29",
    "name": "Monthly 29",
    "price": 10.00,
    "currency": "USD",
    "cycle": "monthly",
    "nextCharge": "2027-01-29",
    "icon": "",
    "color": "#0071E3",
    "account": "edge@example.com"
  },
  {
    "id": "m-day-30",
    "name": "Monthly 30",
    "price": 20.50,
    "currency": "USD",
    "cycle": "monthly",
    "nextCharge": "2027-01-30",
    "icon": "",
    "color": "#34C759",
    "account": "edge@example.com"
  },
  {
    "id": "m-day-31",
    "name": "Monthly 31",
    "price": 30.25,
    "currency": "USD",
    "cycle": "monthly",
    "nextCharge": "2027-01-31",
    "icon": "",
    "color": "#FF9500",
    "account": "edge@example.com"
  },
  {
    "id": "y-leap-29",
    "name": "Leap Yearly",
    "price": 120.00,
    "currency": "USD",
    "cycle": "yearly",
    "nextCharge": "2024-02-29",
    "icon": "",
    "color": "#5856D6",
    "account": "edge@example.com"
  },
  {
    "id": "w-mon",
    "name": "Weekly Plan",
    "price": 4.25,
    "currency": "USD",
    "cycle": "weekly",
    "nextCharge": "2026-01-05",
    "icon": "",
    "color": "#FF2D55",
    "account": "edge@example.com"
  },
  {
    "id": "d-every-1",
    "name": "Every 1 Day",
    "price": 1.00,
    "currency": "USD",
    "cycle": "days",
    "intervalDays": 1,
    "nextCharge": "2026-06-15",
    "icon": "",
    "color": "#32ADE6",
    "account": "edge@example.com"
  },
  {
    "id": "d-every-7",
    "name": "Every 7 Days",
    "price": 7.00,
    "currency": "USD",
    "cycle": "days",
    "intervalDays": 7,
    "nextCharge": "2026-01-03",
    "icon": "",
    "color": "#AF52DE",
    "account": "edge@example.com"
  },
  {
    "id": "d-every-90",
    "name": "Every 90 Days",
    "price": 45.00,
    "currency": "USD",
    "cycle": "days",
    "intervalDays": 90,
    "nextCharge": "2027-03-01",
    "icon": "",
    "color": "#00A896",
    "account": "edge@example.com"
  },
  {
    "id": "d-every-365",
    "name": "Every 365 Days",
    "price": 99.00,
    "currency": "USD",
    "cycle": "days",
    "intervalDays": 365,
    "nextCharge": "2026-02-28",
    "icon": "",
    "color": "#5E5CE6",
    "account": "edge@example.com"
  }
]
EOF

python3 - "$NODE_BIN" "$ZIG_BIN" "$TMPDIR_ROOT/subscriptions.json" "$TMPDIR_ROOT/edge.json" "$WORKERS" "$ZIG_TZ" <<'PY'
import concurrent.futures
import datetime
import json
import os
import subprocess
import sys

node_bin, zig_bin, data_path, edge_path, workers_str, zig_tz = sys.argv[1:7]
workers = max(1, int(workers_str))

zig_env = os.environ.copy()
if zig_tz:
    zig_env["TZ"] = zig_tz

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

def run_pair(args, path):
    full_args = list(args) + ["-data", path]
    rn = subprocess.run([node_bin] + full_args, capture_output=True, text=True)
    rz = subprocess.run([zig_bin] + full_args, capture_output=True, text=True, env=zig_env)
    return rn, rz

def check_due(target_path, dates, label):
    mismatches = []
    exact_text_diffs = 0

    def task(d):
        rn, rz = run_pair(["-due", "-date", d, "-json"], target_path)
        if rn.returncode != 0 or rz.returncode != 0:
            return (d, False, f"exit node={rn.returncode} ({rn.stderr.strip()}) zig={rz.returncode} ({rz.stderr.strip()})", False)
        exact = rn.stdout == rz.stdout
        try:
            jn = json.loads(rn.stdout)
            jz = json.loads(rz.stdout)
        except json.JSONDecodeError as e:
            return (d, False, f"json decode error: {e}", exact)
        if canonicalize(jn) != canonicalize(jz):
            return (d, False, f"node={jn} zig={jz}", exact)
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

def check_list(target_path, months, label):
    data_accounts = load_data_accounts(target_path)
    mismatches = []
    exact_text_diffs = 0
    total_norm_subtotals = 0
    today_mismatch_count = 0

    def task(m):
        rn, rz = run_pair(["-list", "-month", m, "-json"], target_path)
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
            if today_diff:
                today_mismatch_count += 1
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

# Build 2026-01-01 .. 2028-12-31 (1096 days).
start = datetime.date(2026, 1, 1)
end = datetime.date(2028, 12, 31)
all_dates = []
cur = start
while cur <= end:
    all_dates.append(cur.isoformat())
    cur += datetime.timedelta(days=1)

# Build 2026-01 .. 2028-12 (36 months).
all_months = [f"{y:04d}-{m:02d}" for y in range(2026, 2029) for m in range(1, 13)]

# Boundary dates for edge-case -due checks (all 36 months are checked in full via -list).
edge_dates = sorted({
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

print(f"Parity check: workers={workers}, dates={len(all_dates)}, months={len(all_months)}, edge_dates={len(edge_dates)}")
total_mismatches = 0
total_mismatches += check_due(data_path, all_dates, "data")
total_mismatches += check_list(data_path, all_months, "data")
total_mismatches += check_due(edge_path, edge_dates, "edge")
total_mismatches += check_list(edge_path, all_months, "edge")

if total_mismatches > 0:
    print(f"FAIL: {total_mismatches} total mismatch(es).")
    sys.exit(1)
print("PASS: 0 structural mismatches across all suites.")
PY
