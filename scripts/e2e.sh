#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ZIG_BIN="${ZIG_BIN:-$REPO_ROOT/zig-out/bin/subwatch}"

if [[ ! -x "$ZIG_BIN" ]]; then
  echo "Error: Zig binary not executable: $ZIG_BIN" >&2
  exit 1
fi

TMPDIR_ROOT="$(mktemp -d /tmp/subwatch-e2e.XXXXXX)"
SLEEPER_PID=""
cleanup() {
  if [[ -n "$SLEEPER_PID" ]]; then
    kill "$SLEEPER_PID" 2>/dev/null || true
    wait "$SLEEPER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR_ROOT"
}
trap cleanup EXIT

export XDG_DATA_HOME="$TMPDIR_ROOT/xdg"
DATA_DIR="$XDG_DATA_HOME/subwatch"
DATA_FILE="$DATA_DIR/subscriptions.json"
CONFIG_FILE="$DATA_DIR/config.json"
ICONS_DIR="$DATA_DIR/icons"
PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    ok "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    ok "$label"
  else
    fail "$label (missing '$needle')"
  fi
}

assert_error() {
  local label="$1"
  shift
  local out err rc lines first
  out="$TMPDIR_ROOT/stdout"
  err="$TMPDIR_ROOT/stderr"
  set +e
  "$ZIG_BIN" "$@" >"$out" 2>"$err"
  rc=$?
  set -e
  if [[ $rc -ne 1 ]]; then
    fail "$label (expected exit 1, got $rc; stderr=$(tr '\n' ' ' <"$err"))"
    return
  fi
  lines="$(wc -l <"$err" | tr -d ' ')"
  first="$(head -n 1 "$err")"
  if [[ "$lines" -ne 1 ]]; then
    fail "$label (expected 1 stderr line, got $lines: $(cat "$err"))"
    return
  fi
  if [[ "$first" != Error:\ * ]]; then
    fail "$label (stderr does not start with 'Error: ': $first)"
    return
  fi
  ok "$label"
}

assert_error_contains() {
  local label="$1" expected_sub="$2"
  shift 2
  local out err rc lines first
  out="$TMPDIR_ROOT/stdout"
  err="$TMPDIR_ROOT/stderr"
  set +e
  "$ZIG_BIN" "$@" >"$out" 2>"$err"
  rc=$?
  set -e
  if [[ $rc -ne 1 ]]; then
    fail "$label (expected exit 1, got $rc; stderr=$(tr '\n' ' ' <"$err"))"
    return
  fi
  lines="$(wc -l <"$err" | tr -d ' ')"
  first="$(head -n 1 "$err")"
  if [[ "$lines" -ne 1 ]]; then
    fail "$label (expected 1 stderr line, got $lines: $(cat "$err"))"
    return
  fi
  if [[ "$first" != Error:\ * ]]; then
    fail "$label (stderr does not start with 'Error: ': $first)"
    return
  fi
  if [[ "$first" != *"$expected_sub"* ]]; then
    fail "$label (expected substring '$expected_sub', got '$first')"
    return
  fi
  ok "$label"
}

assert_error_preserves_file() {
  local label="$1" file_path="$2"
  shift 2
  local before after
  before="$(sha256sum "$file_path" | awk '{print $1}')"
  assert_error "$label" "$@"
  after="$(sha256sum "$file_path" | awk '{print $1}')"
  if [[ "$before" != "$after" ]]; then
    fail "$label modified data file"
  fi
}

make_tiny_png() {
  local dest="$1"
  python3 - "$dest" <<'PY'
import struct, sys, zlib
w, h = 24, 24
raw = b"".join(b"\x00" + b"\x00\x71\xe3\xff" * w for _ in range(h))
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f:
    f.write(png)
PY
}

check_png_dims() {
  local path="$1" expected_w="$2" min_h="$3"
  python3 - "$path" "$expected_w" "$min_h" <<'PY'
import struct, sys
path, exp_w, min_h = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as f:
    data = f.read(24)
assert len(data) == 24, "file too short"
assert data[:8] == b"\x89PNG\r\n\x1a\n", "bad PNG signature"
assert data[12:16] == b"IHDR", "missing IHDR"
w, h = struct.unpack(">II", data[16:24])
assert w == exp_w and h >= min_h, f"unexpected dimensions: {w}x{h} (expected {exp_w}x>={min_h})"
print(f"{w}x{h}")
PY
}

# ============================================================================
# Group 1: Core CLI lifecycle, help text, CRUD, dual -icon, shared icon cleanup
# ============================================================================

HELP_OUT="$("$ZIG_BIN" -h)"
if [[ -n "$HELP_OUT" ]]; then
  ok "-h prints help and exits 0"
else
  fail "-h produced empty output"
fi
assert_contains "-h documents -html" "$HELP_OUT" "-html"
assert_contains "-h documents -init" "$HELP_OUT" "-init"
assert_contains "-h documents -browser" "$HELP_OUT" "-browser"
if printf '%s' "$HELP_OUT" | grep -qE 'America/|CAD|simple-icons'; then
  fail "-h contains legacy hardcoded defaults"
else
  ok "-h has no legacy hardcoded defaults"
fi

# -init creates file + icons dir; second -init leaves file untouched.
INIT1="$("$ZIG_BIN" -init)"
if [[ -f "$DATA_FILE" && -d "$ICONS_DIR" ]]; then
  ok "-init creates subscriptions.json and icons dir"
else
  fail "-init did not create $DATA_FILE and $ICONS_DIR"
fi
BEFORE_INIT2="$(cat "$DATA_FILE")"
INIT2="$("$ZIG_BIN" -init)"
AFTER_INIT2="$(cat "$DATA_FILE")"
assert_eq "second -init preserves file content" "$BEFORE_INIT2" "$AFTER_INIT2"
if printf '%s' "$INIT2" | grep -qi "exist"; then
  ok "second -init reports file already exists"
else
  fail "second -init did not report existing file (got: $INIT2)"
fi

# Create valid local SVG and PNG icons in $ICONS_DIR (zero network dependency).
cat > "$ICONS_DIR/demo-app.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="12" fill="#0071E3"/>
  <text x="32" y="42" text-anchor="middle" font-size="32" fill="#FFFFFF">D</text>
</svg>
EOF
make_tiny_png "$ICONS_DIR/shared-app.png"

# -add with explicit SVG icon (default currency USD, no warning on empty file).
ADD1_ERR="$TMPDIR_ROOT/add1.err"
ADD1_JSON="$("$ZIG_BIN" -add -id demo-app -name "Demo App" -price 15.99 -cycle monthly -next 2027-01-15 -account alice@example.com -icon icons/demo-app.svg -json 2>"$ADD1_ERR")"
python3 - "$ADD1_JSON" <<'PY' && ok "-add -json uses default USD currency and explicit iconSource" || fail "-add -json unexpected: $ADD1_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "add"
assert d["iconSource"] == "explicit"
assert d["subscription"]["id"] == "demo-app"
assert d["subscription"]["currency"] == "USD"
assert "warning" not in d
PY
if [[ -s "$ADD1_ERR" ]]; then
  fail "first -add on empty file emitted unexpected stderr: $(cat "$ADD1_ERR")"
else
  ok "first -add on empty file emits no account warning"
fi

# Dual-purpose -icon before -add acts as value flag; new account emits warning.
ADD2_ERR="$TMPDIR_ROOT/add2.err"
ADD2_JSON="$("$ZIG_BIN" -icon icons/shared-app.png -add -id shared-a -name "Shared A" -price 19.50 -currency USD -cycle days -every 14 -next 2027-01-20 -account bob@example.com -json 2>"$ADD2_ERR")"
python3 - "$ADD2_JSON" <<'PY' && ok "-icon before -add acts as value flag and warns on new account" || fail "-icon before -add unexpected: $ADD2_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "add"
assert d["iconSource"] == "explicit"
assert d["subscription"]["icon"] == "icons/shared-app.png"
assert d["subscription"]["intervalDays"] == 14
assert "warning" in d
PY
if grep -q 'Warning: New account "bob@example.com"' "$ADD2_ERR"; then
  ok "new account warning written to stderr"
else
  fail "missing new account warning on stderr: $(cat "$ADD2_ERR")"
fi

# Second row sharing icons/shared-app.png (tests shared icon retention on -rm).
"$ZIG_BIN" -add -id shared-b -name "Shared B" -price 25.00 -currency USD -cycle days -every 30 -next 2027-01-20 -account bob@example.com -icon icons/shared-app.png -json >/dev/null 2>/dev/null
ok "-add second row sharing PNG icon succeeds"

# -list text & JSON filtering.
LIST_TXT="$("$ZIG_BIN" -list -month 2027-01)"
assert_contains "-list text contains Upcoming" "$LIST_TXT" "Upcoming"

LIST_JSON="$("$ZIG_BIN" -list -month 2027-01 -account alice -json)"
python3 - "$LIST_JSON" <<'PY' && ok "-list -month -account (local part) -json filters accurately" || fail "-list filtered unexpected: $LIST_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["month"] == "2027-01"
assert d["account"] == "alice@example.com"
assert d["subtotals"] == []
ids = [x["id"] for x in d["upcoming"] + d["paid"]]
assert ids == ["demo-app"], f"unexpected ids: {ids}"
PY

LIST_ALL_JSON="$("$ZIG_BIN" -list -month 2027-01 -account ALL -json)"
python3 - "$LIST_ALL_JSON" <<'PY' && ok "-list -account ALL returns unfiltered subtotals" || fail "-list ALL unexpected: $LIST_ALL_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["account"] is None
assert len(d["subtotals"]) == 2
assert [s["account"] for s in d["subtotals"]] == ["alice@example.com", "bob@example.com"]
PY

# -set updates fields, rejects -every when switching off days, clears intervalDays.
assert_error "-set rejects -every when cycle is not days" \
  -set -id shared-a -cycle monthly -every 7

SET_JSON="$("$ZIG_BIN" -set -id shared-a -cycle monthly -name "Shared A Monthly" -price 16.50 -icon "" -json)"
python3 - "$SET_JSON" <<'PY' && ok "-set clears intervalDays and icon when switching cycle to monthly" || fail "-set unexpected: $SET_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "set"
sub = d["subscription"]
assert sub["name"] == "Shared A Monthly"
assert abs(sub["price"] - 16.5) < 1e-9
assert sub["cycle"] == "monthly"
assert "intervalDays" not in sub
assert sub.get("icon", "") == ""
PY

# -set back to referencing icons/shared-app.png so we can test shared deletion.
"$ZIG_BIN" -set -id shared-a -icon icons/shared-app.png >/dev/null

# -due across month/year boundary using a synthetic row.
"$ZIG_BIN" -add -id ny-plan -name "NewYear Plan" -price 99.00 -currency USD -cycle yearly -next 2026-01-01 -account alice@example.com -icon "" >/dev/null
"$ZIG_BIN" -add -id dec-end-z -name "Zulu" -price 15.00 -currency USD -cycle monthly -next 2026-12-31 -account alice@example.com -icon "" >/dev/null
"$ZIG_BIN" -add -id dec-end-a -name "Alpha" -price 5.00 -currency USD -cycle monthly -next 2026-12-31 -account alice@example.com -icon "" >/dev/null

DUE_JSON="$("$ZIG_BIN" -due -date 2026-12-31 -json)"
python3 - "$DUE_JSON" <<'PY' && ok "-due crosses year boundary and sorts by name" || fail "-due year-boundary unexpected: $DUE_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert set(d.keys()) == {"today", "tomorrow"}, f"unexpected keys: {list(d.keys())}"
assert [x["id"] for x in d["today"]] == ["dec-end-a", "dec-end-z"]
assert [x["date"] for x in d["today"]] == ["2026-12-31", "2026-12-31"]
assert [x["id"] for x in d["tomorrow"]] == ["ny-plan"]
assert [x["date"] for x in d["tomorrow"]] == ["2027-01-01"]
assert "currency" not in d["today"][0]
assert "cycle" not in d["today"][0]
PY

DUE_TXT="$("$ZIG_BIN" -due -date 2027-06-05)"
assert_contains "-due text shows empty Today marker" "$DUE_TXT" "Today (2027-06-05): none"
assert_contains "-due text shows empty Tomorrow marker" "$DUE_TXT" "Tomorrow (2027-06-06): none"

# -rm shared icon lifecycle.
RM1_JSON="$("$ZIG_BIN" -rm -id shared-a -json)"
python3 - "$RM1_JSON" <<'PY' && ok "-rm first row keeps shared PNG icon" || fail "-rm shared-a unexpected: $RM1_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "rm"
assert d["removed"]["id"] == "shared-a"
assert d["iconDeleted"] is False
assert d["iconKeptShared"] is True
PY
if [[ -f "$ICONS_DIR/shared-app.png" ]]; then
  ok "shared PNG still exists after removing first reference"
else
  fail "shared PNG deleted prematurely"
fi

RM2_JSON="$("$ZIG_BIN" -rm -id shared-b -json)"
python3 - "$RM2_JSON" <<'PY' && ok "-rm last row deletes unreferenced PNG icon" || fail "-rm shared-b unexpected: $RM2_JSON"
import json, sys
d = json.loads(sys.argv[1])
assert d["iconDeleted"] is True
assert d["iconKeptShared"] is False
PY
if [[ ! -f "$ICONS_DIR/shared-app.png" ]]; then
  ok "shared PNG removed after deleting last reference"
else
  fail "shared PNG left behind after deleting last reference"
fi

# ============================================================================
# Group 2: Recurrence, rounding, currency, accounts, and timezone edge cases
# ============================================================================

REC_FILE="$TMPDIR_ROOT/recurrence.json"
cat > "$REC_FILE" <<'EOF'
[
  {"id":"m-31","name":"Monthly 31","price":10.00,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-31","icon":"","account":"acct1@example.com"},
  {"id":"m-30","name":"Monthly 30","price":11.00,"currency":"USD","cycle":"monthly","nextCharge":"2027-04-30","icon":"","account":"acct1@example.com"},
  {"id":"m-29","name":"Monthly 29","price":12.00,"currency":"USD","cycle":"monthly","nextCharge":"2024-02-29","icon":"","account":"acct1@example.com"},
  {"id":"y-29","name":"Yearly Leap","price":100.00,"currency":"USD","cycle":"yearly","nextCharge":"2024-02-29","icon":"","account":"acct2@example.com"},
  {"id":"wk-wed","name":"Weekly Wed","price":5.00,"currency":"USD","cycle":"weekly","nextCharge":"2027-03-10","icon":"","account":"acct2@example.com"},
  {"id":"d-1","name":"Every 1 Day","price":1.00,"currency":"USD","cycle":"days","intervalDays":1,"nextCharge":"2027-02-15","icon":"","account":"acct1@example.com"},
  {"id":"d-7","name":"Every 7 Days","price":2.00,"currency":"USD","cycle":"days","intervalDays":7,"nextCharge":"2027-03-10","icon":"","account":"acct1@example.com"},
  {"id":"d-90","name":"Every 90 Days","price":30.00,"currency":"USD","cycle":"days","intervalDays":90,"nextCharge":"2027-04-01","icon":"","account":"acct2@example.com"},
  {"id":"d-365","name":"Every 365 Days","price":99.00,"currency":"USD","cycle":"days","intervalDays":365,"nextCharge":"2025-03-01","icon":"","account":"acct2@example.com"}
]
EOF

python3 - "$ZIG_BIN" "$REC_FILE" <<'PY' && ok "recurrence suite: clamping, leap years, 2100 non-leap, weekly, days, backward projection" || fail "recurrence suite failed"
import json, subprocess, sys

zig_bin, rec_file = sys.argv[1], sys.argv[2]

def dates_for(month, sub_id):
    r = subprocess.run([zig_bin, "-list", "-month", month, "-data", rec_file, "-json"], capture_output=True, text=True, check=True)
    d = json.loads(r.stdout)
    return sorted(x["date"] for x in (d["paid"] + d["upcoming"]) if x["id"] == sub_id)

# Monthly EOM clamping (29, 30, 31) and no drift after Feb.
assert dates_for("2027-02", "m-31") == ["2027-02-28"]
assert dates_for("2027-03", "m-31") == ["2027-03-31"]
assert dates_for("2027-04", "m-31") == ["2027-04-30"]
assert dates_for("2028-02", "m-31") == ["2028-02-29"]
assert dates_for("2100-02", "m-31") == ["2100-02-28"]  # century non-leap

assert dates_for("2027-02", "m-30") == ["2027-02-28"]
assert dates_for("2028-02", "m-30") == ["2028-02-29"]

assert dates_for("2025-02", "m-29") == ["2025-02-28"]
assert dates_for("2025-03", "m-29") == ["2025-03-29"]

# Yearly Feb 29 forward and backward.
assert dates_for("2025-01", "y-29") == []
assert dates_for("2025-02", "y-29") == ["2025-02-28"]
assert dates_for("2026-02", "y-29") == ["2026-02-28"]
assert dates_for("2028-02", "y-29") == ["2028-02-29"]
assert dates_for("2100-02", "y-29") == ["2100-02-28"]
assert dates_for("2020-02", "y-29") == ["2020-02-29"]  # backward
assert dates_for("2021-02", "y-29") == ["2021-02-28"]  # backward

# Weekly forward and backward across month boundaries.
assert dates_for("2027-02", "wk-wed") == ["2027-02-03", "2027-02-10", "2027-02-17", "2027-02-24"]
assert dates_for("2027-03", "wk-wed") == ["2027-03-03", "2027-03-10", "2027-03-17", "2027-03-24", "2027-03-31"]
assert dates_for("2027-04", "wk-wed") == ["2027-04-07", "2027-04-14", "2027-04-21", "2027-04-28"]

# Weekly crossing year boundary (2026-12-30 -> 2027-01-06).
assert dates_for("2026-12", "wk-wed")[-1] == "2026-12-30"
assert dates_for("2027-01", "wk-wed")[0] == "2027-01-06"

# Days cycle: 1, 7, 90, 365 (forward & backward across leap day).
d1_feb = dates_for("2027-02", "d-1")
assert len(d1_feb) == 28 and d1_feb[0] == "2027-02-01" and d1_feb[-1] == "2027-02-28"
assert len(dates_for("2028-02", "d-1")) == 29
assert dates_for("2027-02", "d-7") == ["2027-02-03", "2027-02-10", "2027-02-17", "2027-02-24"]
assert dates_for("2027-01", "d-90") == ["2027-01-01"]
assert dates_for("2027-06", "d-90") == ["2027-06-30"]
assert dates_for("2024-03", "d-365") == ["2024-03-01"]
assert dates_for("2023-03", "d-365") == ["2023-03-02"]
PY

# Paid vs upcoming boundary, name tie-break, rounding, subtotals, No account.
REPORT_FILE="$TMPDIR_ROOT/report.json"
cat > "$REPORT_FILE" <<'EOF'
[
  {"id":"past","name":"zeta","price":10.10,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-05","account":"user@one.test"},
  {"id":"today_b","name":"Beta","price":20.20,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","account":"user@one.test"},
  {"id":"today_a","name":"beta","price":0.01,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","account":"user@two.test"},
  {"id":"later","name":"Alpha","price":30.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-20"},
  {"id":"yr_off","name":"Yearly Other","price":99.00,"currency":"USD","cycle":"yearly","nextCharge":"2026-01-15","account":"idle@one.test"}
]
EOF

# Verify paid vs upcoming boundary (date == today is upcoming), tie-break, rounding, subtotals, No account.
python3 - "$ZIG_BIN" "$REPORT_FILE" <<'PY' && ok "list report: rounding, subtotals, No account, filtered empty subtotals, and html paid/upcoming boundary" || fail "list report assertions failed"
import json, subprocess, sys

zig_bin, report_file = sys.argv[1], sys.argv[2]

# Check -list -json rounding, subtotals, zero-total account, and No account.
r = subprocess.run([zig_bin, "-list", "-month", "2026-12", "-data", report_file, "-json"], capture_output=True, text=True, check=True)
d = json.loads(r.stdout)
assert d["currency"] == "USD"
assert abs(d["total"] - 60.31) < 1e-9, f"total={d['total']}"
assert [s["account"] for s in d["subtotals"]] == ["idle@one.test", "user@one.test", "user@two.test", None]
assert d["subtotals"][0]["total"] == 0
assert abs(d["subtotals"][1]["total"] - 30.3) < 1e-9
assert abs(d["subtotals"][2]["total"] - 0.01) < 1e-9
assert abs(d["subtotals"][3]["total"] - 30.0) < 1e-9

# Filtered report omits subtotals.
rf = subprocess.run([zig_bin, "-list", "-month", "2026-12", "-account", "USER@ONE.TEST", "-data", report_file, "-json"], capture_output=True, text=True, check=True)
df = json.loads(rf.stdout)
assert df["account"] == "user@one.test"
assert df["subtotals"] == []
assert sorted(x["id"] for x in (df["paid"] + df["upcoming"])) == ["past", "today_b"]

# Exact paid vs upcoming boundary (date == today -> upcoming) and case-insensitive tie-break (beta before Beta).
rh = subprocess.run([zig_bin, "-html", "-month", "2026-12", "-today", "2026-12-15", "-data", report_file], capture_output=True, text=True, check=True)
html = rh.stdout
assert 'class="sub-row sub-row--paid" data-id="past"' in html
assert 'class="sub-row sub-row--paid" data-id="today_a"' not in html
assert 'class="sub-row sub-row--paid" data-id="today_b"' not in html
pos_a = html.index('data-id="today_a"')
pos_b = html.index('data-id="today_b"')
pos_l = html.index('data-id="later"')
assert pos_a < pos_b < pos_l, f"bad sort order: {pos_a}, {pos_b}, {pos_l}"
PY
CURR_DIR="$TMPDIR_ROOT/curr"
mkdir -p "$CURR_DIR"
cat > "$CURR_DIR/subscriptions.json" <<'EOF'
[
  {"id":"c-usd","name":"USD Item","price":1234.56,"currency":"USD","cycle":"monthly","nextCharge":"2027-03-10","account":"a@example.com"},
  {"id":"c-eur","name":"EUR Item","price":12.50,"currency":"EUR","cycle":"monthly","nextCharge":"2027-03-11","account":"a@example.com"},
  {"id":"c-gbp","name":"GBP Item","price":999.99,"currency":"GBP","cycle":"monthly","nextCharge":"2027-03-12","account":"a@example.com"},
  {"id":"c-jpy","name":"JPY Item","price":5000,"currency":"JPY","cycle":"monthly","nextCharge":"2027-03-13","account":"a@example.com"},
  {"id":"c-chf","name":"CHF Item","price":42.10,"currency":"CHF","cycle":"monthly","nextCharge":"2027-03-14","account":"a@example.com"},
  {"id":"c-xyz","name":"XYZ Item","price":1234567.89,"currency":"XYZ","cycle":"monthly","nextCharge":"2027-03-15","account":"a@example.com"}
]
EOF
CURR_TXT="$("$ZIG_BIN" -list -month 2027-03 -data "$CURR_DIR/subscriptions.json")"
assert_contains "currency format USD" "$CURR_TXT" '$1,234.56'
assert_contains "currency format EUR" "$CURR_TXT" '€12.50'
assert_contains "currency format GBP" "$CURR_TXT" '£999.99'
assert_contains "currency format JPY" "$CURR_TXT" '¥5,000.00'
assert_contains "currency format CHF" "$CURR_TXT" 'CHF 42.10'
assert_contains "currency format fallback XYZ" "$CURR_TXT" 'XYZ 1,234,567.89'

# Empty list text markers.
EMPTY_DATA="$TMPDIR_ROOT/empty.json"
printf '[]\n' > "$EMPTY_DATA"
EMPTY_TXT="$("$ZIG_BIN" -list -month 2027-03 -data "$EMPTY_DATA")"
assert_contains "empty -list shows Upcoming (0): none" "$EMPTY_TXT" "Upcoming (0): none"
assert_contains "empty -list shows Paid (0): none" "$EMPTY_TXT" "Paid (0): none"

# Ambiguous account local-part check.
AMBIG_DATA="$TMPDIR_ROOT/ambig.json"
cat > "$AMBIG_DATA" <<'EOF'
[
  {"id":"a1","name":"One","price":10,"currency":"USD","cycle":"monthly","nextCharge":"2027-03-01","account":"alex@one.test"},
  {"id":"a2","name":"Two","price":10,"currency":"USD","cycle":"monthly","nextCharge":"2027-03-01","account":"alex@two.test"}
]
EOF
assert_error_contains "ambiguous -account local part fails" "alex" -list -account alex -data "$AMBIG_DATA"

# Timezone handling: $TZ, config.json precedence, invalid tz fallback, traversal tz fallback.
TZ_DIR="$TMPDIR_ROOT/tz"
mkdir -p "$TZ_DIR"
printf '[]\n' > "$TZ_DIR/subscriptions.json"

python3 - "$ZIG_BIN" "$TZ_DIR" <<'PY' && ok "timezone resolution: UTC, America/New_York, Asia/Tokyo, config.json precedence" || fail "timezone resolution failed"
import datetime, json, os, subprocess, sys
from zoneinfo import ZoneInfo

zig_bin, tz_dir = sys.argv[1], sys.argv[2]
data_path = os.path.join(tz_dir, "subscriptions.json")
cfg_path = os.path.join(tz_dir, "config.json")

for tz_name in ("UTC", "America/New_York", "Asia/Tokyo"):
    env = os.environ.copy()
    env["TZ"] = tz_name
    before = datetime.datetime.now(ZoneInfo(tz_name)).date().isoformat()
    r = subprocess.run([zig_bin, "-list", "-data", data_path, "-json"], capture_output=True, text=True, env=env, check=True)
    after = datetime.datetime.now(ZoneInfo(tz_name)).date().isoformat()
    got = json.loads(r.stdout)["today"]
    assert got in (before, after), f"tz={tz_name}: got {got}, expected {before}..{after}"
    assert "Warning:" not in r.stderr, f"tz={tz_name}: unexpected warning: {r.stderr}"

# config.json timezone takes precedence over $TZ; currency overrides default USD.
with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump({"timezone": "Europe/Berlin", "currency": "EUR"}, f)
env = os.environ.copy()
env["TZ"] = "Pacific/Kiritimati"
before = datetime.datetime.now(ZoneInfo("Europe/Berlin")).date().isoformat()
r = subprocess.run([zig_bin, "-list", "-data", data_path, "-json"], capture_output=True, text=True, env=env, check=True)
after = datetime.datetime.now(ZoneInfo("Europe/Berlin")).date().isoformat()
d = json.loads(r.stdout)
assert d["today"] in (before, after), f"config tz precedence failed: got {d['today']}, expected {before}..{after}"
assert d["currency"] == "EUR", f"config currency failed: got {d['currency']}"
os.remove(cfg_path)
PY

TZ_BAD_ERR="$TMPDIR_ROOT/tz-bad.err"
TZ=NoSuch/Zone "$ZIG_BIN" -list -data "$TZ_DIR/subscriptions.json" -json >/dev/null 2>"$TZ_BAD_ERR"
if grep -q 'Warning: Timezone "NoSuch/Zone"' "$TZ_BAD_ERR"; then
  ok "invalid TZ warns and falls back to UTC"
else
  fail "invalid TZ missing warning: $(cat "$TZ_BAD_ERR")"
fi

TZ_TRAV_ERR="$TMPDIR_ROOT/tz-trav.err"
TZ="../etc/passwd" "$ZIG_BIN" -list -data "$TZ_DIR/subscriptions.json" -json >/dev/null 2>"$TZ_TRAV_ERR"
if grep -q 'Warning: Timezone "../etc/passwd"' "$TZ_TRAV_ERR"; then
  ok "path-traversal TZ warns and falls back safely to UTC"
else
  fail "path-traversal TZ missing warning: $(cat "$TZ_TRAV_ERR")"
fi

# ============================================================================
# Group 3: Validation errors, exit codes, and data preservation
# ============================================================================

# CLI parsing & flag validation errors.
assert_error "unknown single-dash flag" -bogus
assert_error "unknown double-dash flag" --list
assert_error "unknown double-dash=val flag" --month=2027-01
assert_error "unexpected bareword argument" bareword
assert_error "duplicate value flag" -list -month 2027-01 -month 2027-02
assert_error "duplicate bool flag" -list -json -json
assert_error "missing action"
assert_error "multiple actions" -list -due
assert_error "duplicate action" -list -list
assert_error "disallowed -data with -h" -h -data "$DATA_FILE"
assert_error "disallowed -json with -shot" -shot -json
assert_error "disallowed -json with -html" -html -json
assert_error "disallowed -today with -list" -list -today 2027-01-01
assert_error "missing value for -month" -list -month
assert_error "flag consumed where value expected (-month -json)" -list -month -json
assert_error "flag consumed where value expected (-icon -name)" -add -id a -icon -name Foo

assert_error "invalid -id leading hyphen" -add -id -bad -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -id path traversal" -add -id "../escape" -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -id dot" -add -id "bad.id" -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "empty -name" -add -id ok-name -name "   " -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "negative -price" -add -id bad-p1 -name "Bad" -price -5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "alpha -price" -add -id bad-p2 -name "Bad" -price abc -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "trailing-dot -price" -add -id bad-p3 -name "Bad" -price 12. -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "leading-dot -price" -add -id bad-p4 -name "Bad" -price .5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "scientific -price" -add -id bad-p5 -name "Bad" -price 1e3 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -every zero" -add -id bad-e1 -name "Bad" -price 5 -cycle days -every 0 -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -every leading zero" -add -id bad-e2 -name "Bad" -price 5 -cycle days -every 07 -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -cycle" -add -id bad-cy -name "Bad" -price 5 -cycle quarterly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -currency short" -add -id bad-cu -name "Bad" -price 5 -currency EU -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
assert_error "invalid -date Feb 30" -due -date 2027-02-30
assert_error "invalid -date non-leap Feb 29" -due -date 2027-02-29
assert_error "invalid -month 13" -list -month 2027-13
assert_error "invalid -today bad format" -html -today 2027/01/01 -o "$TMPDIR_ROOT/bad.html"
assert_error "invalid -color word" -add -id bad-col -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -color blue -account alice@example.com -icon ""
assert_error "invalid -account email" -add -id bad-ac -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account not-an-email -icon ""
assert_error "unknown -account on -list" -list -account nobody@example.com
assert_error "unknown -highlight on -shot" -shot -highlight nonexistent -o "$TMPDIR_ROOT/bad.png"
assert_error "unknown -id on -set" -set -id nonexistent -price 1.00
assert_error "unknown -id on -rm" -rm -id nonexistent
assert_error "unknown -id on -icon" -icon -id nonexistent
assert_error "whitespace-only -data path" -list -data "   "

# Duplicate id (exact and case-insensitive) leaves data file untouched.
"$ZIG_BIN" -add -id dup-check -name "Dup" -price 5.00 -currency USD -cycle monthly -next 2027-01-05 -account alice@example.com -icon "" >/dev/null
assert_error_preserves_file "duplicate id on -add" "$DATA_FILE" \
  -add -id dup-check -name "Dup 2" -price 6.00 -currency USD -cycle monthly -next 2027-01-06 -account alice@example.com -icon ""
assert_error_preserves_file "case-insensitive duplicate id on -add" "$DATA_FILE" \
  -add -id DUP-CHECK -name "Dup 3" -price 6.00 -currency USD -cycle monthly -next 2027-01-06 -account alice@example.com -icon ""

# Missing data file.
assert_error "missing data file" -list -data "$TMPDIR_ROOT/does-not-exist.json"

# Schema validation errors on crafted files (and verify bytes untouched).
SCHEMA_DIR="$TMPDIR_ROOT/schema"
mkdir -p "$SCHEMA_DIR"
check_bad_schema() {
  local label="$1" payload="$2" expected="$3"
  local f="$SCHEMA_DIR/bad.json"
  printf '%s' "$payload" > "$f"
  local before after
  before="$(sha256sum "$f" | awk '{print $1}')"
  assert_error_contains "schema: $label" "$expected" -list -data "$f"
  after="$(sha256sum "$f" | awk '{print $1}')"
  if [[ "$before" != "$after" ]]; then
    fail "schema: $label modified file"
  fi
}

check_bad_schema "malformed JSON" "{bad" "JSON"
check_bad_schema "object instead of array" '{}' "JSON array"
check_bad_schema "non-object element" '[123]' "expected an object"
check_bad_schema "case-insensitive dup id" '[{"id":"app","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01"},{"id":"APP","name":"B","price":2,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01"}]' "Duplicate subscription id"
check_bad_schema "uppercase cycle" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"Monthly","nextCharge":"2027-01-01"}]' "cycle must be one of"
check_bad_schema "negative price" '[{"id":"a1","name":"A","price":-1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01"}]' "non-negative"
check_bad_schema "lowercase currency" '[{"id":"a1","name":"A","price":1,"currency":"usd","cycle":"monthly","nextCharge":"2027-01-01"}]' "currency"
check_bad_schema "non-integer intervalDays" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"days","intervalDays":3.5,"nextCharge":"2027-01-01"}]' "intervalDays"
check_bad_schema "null intervalDays on monthly" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","intervalDays":null,"nextCharge":"2027-01-01"}]' "intervalDays"
check_bad_schema "missing intervalDays on days" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"days","nextCharge":"2027-01-01"}]' "intervalDays"
check_bad_schema "extra intervalDays on weekly" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"weekly","intervalDays":7,"nextCharge":"2027-01-01"}]' "intervalDays"
check_bad_schema "non-leap Feb 29 nextCharge" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-02-29"}]' "YYYY-MM-DD"
check_bad_schema "non-string icon" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01","icon":42}]' "icon must be a string"
check_bad_schema "invalid hex color" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01","color":"#12"}]' "hex color"
check_bad_schema "invalid account email" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01","account":"bad"}]' "account must be an email"

# Invalid config.json checks.
CFG_DIR="$TMPDIR_ROOT/badcfg"
mkdir -p "$CFG_DIR"
printf '[]\n' > "$CFG_DIR/subscriptions.json"
printf '{"currency":"eur"}\n' > "$CFG_DIR/config.json"
assert_error "config.json invalid lowercase currency" -list -data "$CFG_DIR/subscriptions.json"
printf '[]\n' > "$CFG_DIR/config.json"
assert_error "config.json array instead of object" -list -data "$CFG_DIR/subscriptions.json"
printf '{bad' > "$CFG_DIR/config.json"
assert_error "config.json malformed JSON" -list -data "$CFG_DIR/subscriptions.json"

# ============================================================================
# Group 4: Lock & concurrency (storm, stale dead PID, aged corrupt, live timeout)
# ============================================================================

# 4a. 20 concurrent -add writers.
RACE_DIR="$TMPDIR_ROOT/race"
mkdir -p "$RACE_DIR"
PIDS=()
for i in $(seq 1 20); do
  (
    "$ZIG_BIN" -add -id "race-$i" -name "Race $i" -price "$i.00" -currency USD -cycle monthly -next 2027-02-01 -account alice@example.com -icon "" >/dev/null 2>"$RACE_DIR/err-$i"
    echo $? >"$RACE_DIR/rc-$i"
  ) &
  PIDS+=($!)
done
for pid in "${PIDS[@]}"; do
  wait "$pid"
done

RACE_OK=1
for i in $(seq 1 20); do
  rc="$(cat "$RACE_DIR/rc-$i")"
  if [[ "$rc" -ne 0 ]]; then
    fail "concurrent -add race-$i exited $rc: $(cat "$RACE_DIR/err-$i")"
    RACE_OK=0
  fi
done
if [[ "$RACE_OK" -eq 1 ]]; then
  ok "all 20 concurrent -add processes exited 0"
fi

python3 - "$DATA_FILE" <<'PY' && ok "all 20 concurrent rows exist in valid subscriptions.json" || fail "concurrent race rows missing"
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    rows = json.load(f)
ids = {r["id"] for r in rows}
expected = {f"race-{i}" for i in range(1, 21)}
missing = sorted(expected - ids)
assert not missing, f"missing rows: {missing}"
PY

if [[ -e "$DATA_FILE.lock" ]]; then
  fail "leftover lock file after concurrent race: $DATA_FILE.lock"
else
  ok "no leftover lock file after concurrent race"
fi

# 4b. Stale lock recovery from a guaranteed dead PID.
LOCK_DIR="$TMPDIR_ROOT/locks"
mkdir -p "$LOCK_DIR"
LOCK_DATA="$LOCK_DIR/subscriptions.json"
LOCK_FILE="$LOCK_DATA.lock"
printf '[]\n' > "$LOCK_DATA"

(exit 0) &
DEAD_PID=$!
wait "$DEAD_PID"
printf '{"pid":%d,"time":"2020-01-01T00:00:00.000Z"}\n' "$DEAD_PID" > "$LOCK_FILE"
"$ZIG_BIN" -add -id stale-ok -name "Stale Recovered" -price 9.99 -currency USD -cycle monthly -next 2027-03-01 -account alice@example.com -icon "" -data "$LOCK_DATA" >/dev/null
if [[ ! -e "$LOCK_FILE" ]]; then
  ok "stale dead-PID lock recovered and cleaned up"
else
  fail "stale dead-PID lock file still present"
fi

# 4c. Corrupt lock aged > 10s (default_corrupt_stale_ms = 10000ms) is recovered.
printf '{corrupt' > "$LOCK_FILE"
touch -d '15 seconds ago' "$LOCK_FILE"
"$ZIG_BIN" -add -id corrupt-ok -name "Corrupt Recovered" -price 10.00 -currency USD -cycle monthly -next 2027-03-02 -account alice@example.com -icon "" -data "$LOCK_DATA" >/dev/null
if [[ ! -e "$LOCK_FILE" ]]; then
  ok "aged corrupt lock recovered and cleaned up"
else
  fail "aged corrupt lock file still present"
fi

# 4d. Live-PID lock causes ~5s timeout and is NOT stolen.
sleep 30 &
SLEEPER_PID=$!
NOW_ISO="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"
LIVE_PAYLOAD="{\"pid\":$SLEEPER_PID,\"time\":\"$NOW_ISO\"}"
printf '%s\n' "$LIVE_PAYLOAD" > "$LOCK_FILE"
BEFORE_LOCK_DATA="$(sha256sum "$LOCK_DATA" | awk '{print $1}')"
assert_error_contains "live-PID lock times out cleanly" "held by pid $SLEEPER_PID" \
  -add -id blocked-live -name "Blocked" -price 5.00 -currency USD -cycle monthly -next 2027-03-03 -account alice@example.com -icon "" -data "$LOCK_DATA"
AFTER_LOCK_DATA="$(sha256sum "$LOCK_DATA" | awk '{print $1}')"
assert_eq "live-PID lock leaves data file untouched" "$BEFORE_LOCK_DATA" "$AFTER_LOCK_DATA"
if [[ -f "$LOCK_FILE" ]] && grep -q "\"pid\":$SLEEPER_PID" "$LOCK_FILE"; then
  ok "live-PID lock was not stolen"
else
  fail "live-PID lock was modified or deleted"
fi
kill "$SLEEPER_PID" 2>/dev/null || true
wait "$SLEEPER_PID" 2>/dev/null || true
SLEEPER_PID=""
rm -f "$LOCK_FILE"

# 4e. Fresh corrupt lock times out cleanly (~5s).
printf 'not-json' > "$LOCK_FILE"
assert_error_contains "fresh corrupt lock times out cleanly" "unreadable or corrupt" \
  -add -id blocked-corrupt -name "Blocked Corrupt" -price 5.00 -currency USD -cycle monthly -next 2027-03-04 -account alice@example.com -icon "" -data "$LOCK_DATA"
rm -f "$LOCK_FILE"

# ============================================================================
# Group 5: Icons & self-contained -html rendering
# ============================================================================

HTML_DIR="$TMPDIR_ROOT/htmltest"
mkdir -p "$HTML_DIR/icons"
printf 'SECRET-CANARY-DO-NOT-LEAK\n' > "$HTML_DIR/secret.txt"
make_tiny_png "$HTML_DIR/icons/alpha.png"
cat > "$HTML_DIR/icons/gamma.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16" fill="#0071e3"/></svg>
EOF
printf '<html>not an image</html>' > "$HTML_DIR/icons/bad.png"

cat > "$HTML_DIR/subscriptions.json" <<'EOF'
[
  {"id":"svc-png","name":"Alpha <script>alert(1)</script> & \"Co\" '1'","price":12.50,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","icon":"icons/alpha.png","color":"#0071e3","account":"acct-a@example.com"},
  {"id":"svc-light","name":"beta service","price":25.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","icon":"icons/missing.png","color":"#ffffff","account":"acct-b@example.com"},
  {"id":"svc-svg","name":"Gamma Paid","price":9.99,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-03","icon":"icons/gamma.svg","color":"#34c759","account":"acct-a@example.com"},
  {"id":"svc-trav","name":"Trav Test","price":4.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-20","icon":"icons/../secret.txt","color":"","account":"acct-a@example.com"},
  {"id":"svc-abs","name":"Abs Test","price":3.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-21","icon":"/etc/passwd","color":"","account":"acct-a@example.com"},
  {"id":"svc-bslash","name":"Slash Test","price":2.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-22","icon":"sub\\bad.png","color":"","account":"acct-a@example.com"},
  {"id":"svc-badimg","name":"Bad Img","price":1.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-23","icon":"icons/bad.png","color":"","account":"acct-a@example.com"}
]
EOF

HTML_OUT="$TMPDIR_ROOT/page.html"
"$ZIG_BIN" -html -month 2026-12 -today 2026-12-10 -highlight svc-light -data "$HTML_DIR/subscriptions.json" -o "$HTML_OUT" >/dev/null
if [[ -f "$HTML_OUT" ]]; then
  ok "-html creates output file"
else
  fail "-html did not create $HTML_OUT"
fi

python3 - "$HTML_OUT" <<'PY' && ok "-html self-contained, zero <script>, icons embedded, escaping, fallback, highlight, +1 badge, 12 spiral rings" || fail "-html assertions failed"
import re, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    html = f.read()

assert html.startswith("<!DOCTYPE html>"), "missing doctype"
assert "<style>" in html and "--radius-card: 24px;" in html, "missing inlined styles"
assert re.search(r"<script\b", html, re.I) is None, "unexpected <script> tag"
assert '<body>' in html, "missing <body> tag"

# Self-contained: no external http(s) resources in link/img/url()/@import.
assert re.search(r'<link\b[^>]*href=["\']?https?://', html, re.I) is None, "external <link>"
assert re.search(r'<img\b[^>]*src=["\']?https?://', html, re.I) is None, "external <img>"
assert re.search(r'@import\s+(?:url\()?["\']?https?://', html, re.I) is None, "external @import"
assert re.search(r'url\(\s*["\']?https?://', html, re.I) is None, "external css url()"

# Icons embedded as base64 data URIs.
assert "data:image/png;base64," in html, "missing embedded PNG icon"
assert "data:image/svg+xml;base64," in html, "missing embedded SVG icon"

# Path traversal canary never leaked.
assert "SECRET-CANARY-DO-NOT-LEAK" not in html, "secret file leaked via path traversal"
assert "root:x:0:0" not in html, "/etc/passwd leaked"

# Escaping of HTML special chars in name.
assert "Alpha &lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;Co&quot; &#39;1&#39;" in html, "name escaping mismatch"

# Letter tile fallbacks (light background gets dark text; null color gets #6e6e73 + white).
assert "background-color:#ffffff;color:#1d1d1f" in html, "missing light-bg dark-fg fallback"
assert ">B</div>" in html, "missing B letter tile"
assert "background-color:#6e6e73;color:#ffffff" in html, "missing default #6e6e73 fallback"

# Multi-charge +1 badge, highlight, paid check, 12 spiral rings.
assert 'class="cal-more-badge" aria-hidden="true">+1</span>' in html, "missing +1 badge"
assert '<div class="cal-icon is-highlighted">' in html, "missing calendar highlight"
assert 'class="sub-row is-highlighted" data-id="svc-light"' in html, "missing row highlight"
assert 'class="sub-row sub-row--paid" data-id="svc-svg"' in html, "missing paid row class"
assert 'class="paid-check"' in html, "missing paid check icon"
assert html.count('<span class="spiral-ring"></span>') == 12, "expected 12 spiral rings"
PY

# -html stdout mode matches -o output.
HTML_STDOUT="$("$ZIG_BIN" -html -month 2026-12 -today 2026-12-10 -highlight svc-light -data "$HTML_DIR/subscriptions.json")"
assert_eq "-html stdout matches -o output" "$(cat "$HTML_OUT")" "$HTML_STDOUT"

# -html account-filtered empty states (paid > 0 & upcoming == 0; and 0 occurrences).
HTML_PAID_ONLY="$("$ZIG_BIN" -html -month 2026-12 -today 2026-12-30 -account acct-b@example.com -data "$HTML_DIR/subscriptions.json")"
assert_contains "-html paid-only shows No remaining charges this month" "$HTML_PAID_ONLY" "No remaining charges this month"
assert_contains "-html account filter shows summary-account-line" "$HTML_PAID_ONLY" 'class="summary-account-line"'

ZERO_DATA="$TMPDIR_ROOT/zero-month.json"
cat > "$ZERO_DATA" <<'EOF'
[
  {"id":"yr-only","name":"Annual Only","price":50.00,"currency":"USD","cycle":"yearly","nextCharge":"2026-12-10","account":"acct-y@example.com"}
]
EOF
HTML_ZERO="$("$ZIG_BIN" -html -month 2027-06 -today 2027-06-01 -account acct-y@example.com -data "$ZERO_DATA")"
assert_contains "-html empty month shows No charges this month" "$HTML_ZERO" "No charges this month"
assert_contains "-html empty month names filtered account" "$HTML_ZERO" "Nothing scheduled for acct-y@example.com"

# Optional offline Tier 3 letter-tile icon fetch check (opt-in to avoid network stalls in default runs).
if [[ "${SUBWATCH_E2E_ICON_FETCH:-0}" == "1" ]]; then
  ICON_JSON="$("$ZIG_BIN" -icon -id svc-trav -domain nonexistent-test-9f8e7d.invalid -data "$HTML_DIR/subscriptions.json" -json)"
  python3 - "$ICON_JSON" "$HTML_DIR" <<'PY' && ok "Tier 3 -icon offline fallback saves valid SVG letter tile" || fail "Tier 3 -icon fallback failed: $ICON_JSON"
import json, os, sys
d = json.loads(sys.argv[1])
assert d["iconSource"] == "letter", f"expected letter, got {d}"
rel = d["subscription"]["icon"]
p = os.path.join(sys.argv[2], rel)
with open(p, "r", encoding="utf-8") as f:
    svg = f.read()
assert "<svg" in svg and "</svg>" in svg, "invalid SVG tile"
PY
fi

# ============================================================================
# Group 6: -shot functional checks (dimensions, tall expansion, browser errors)
# ============================================================================

SHOT_OUT="$TMPDIR_ROOT/shot.png"
"$ZIG_BIN" -shot -month 2026-12 -today 2026-12-10 -highlight svc-light -data "$HTML_DIR/subscriptions.json" -o "$SHOT_OUT" >/dev/null
if [[ -f "$SHOT_OUT" ]] && DIMS="$(check_png_dims "$SHOT_OUT" 2560 1600)"; then
  ok "-shot produces valid PNG ($DIMS)"
else
  fail "-shot PNG missing, invalid, or unexpected dimensions"
fi

# Tall month (20 rows) expands viewport height above 1600px (2x DPR -> >2600px).
TALL_DATA="$TMPDIR_ROOT/tall.json"
python3 - "$TALL_DATA" <<'PY'
import json, sys
rows = [
    {
        "id": f"tall-{i}",
        "name": f"Tall Service {i}",
        "price": 10.0,
        "currency": "USD",
        "cycle": "monthly",
        "nextCharge": "2026-12-15",
        "icon": "",
        "account": "acct-a@example.com",
    }
    for i in range(1, 21)
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(rows, f)
PY
TALL_OUT="$TMPDIR_ROOT/tall.png"
"$ZIG_BIN" -shot -month 2026-12 -today 2026-12-01 -data "$TALL_DATA" -o "$TALL_OUT" >/dev/null
if [[ -f "$TALL_OUT" ]] && TDIMS="$(check_png_dims "$TALL_OUT" 2560 2600)"; then
  ok "-shot tall month expands height ($TDIMS)"
else
  fail "-shot tall month PNG missing or did not expand"
fi

# Missing/bad browser override fails cleanly with one Error: line.
assert_error "-shot with nonexistent -browser fails cleanly" \
  -shot -browser /nonexistent-browser-xyz -data "$HTML_DIR/subscriptions.json" -o "$TMPDIR_ROOT/no-browser.png"

SUBWATCH_BROWSER=/nonexistent-browser-xyz assert_error "-shot with nonexistent SUBWATCH_BROWSER fails cleanly" \
  -shot -data "$HTML_DIR/subscriptions.json" -o "$TMPDIR_ROOT/no-browser-env.png"

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
