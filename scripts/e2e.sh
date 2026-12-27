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
cleanup() {
  rm -rf "$TMPDIR_ROOT"
}
trap cleanup EXIT

export XDG_DATA_HOME="$TMPDIR_ROOT/xdg"
DATA_DIR="$XDG_DATA_HOME/subwatch"
DATA_FILE="$DATA_DIR/subscriptions.json"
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

assert_error() {
  local label="$1"
  shift
  local out err rc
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
  local lines first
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

# 1. -h
HELP_OUT="$("$ZIG_BIN" -h)"
if [[ -n "$HELP_OUT" ]]; then
  ok "-h prints help and exits 0"
else
  fail "-h produced empty output"
fi

# 2. -init creates file, second -init leaves it untouched
INIT1="$("$ZIG_BIN" -init)"
if [[ -f "$DATA_FILE" ]]; then
  ok "-init creates $DATA_FILE"
else
  fail "-init did not create $DATA_FILE"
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

# Create a tiny valid SVG in the icons dir to avoid network fetches.
mkdir -p "$DATA_DIR/icons"
cat > "$DATA_DIR/icons/demo-app.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="12" fill="#0071E3"/>
  <text x="32" y="42" text-anchor="middle" font-size="32" fill="#FFFFFF">D</text>
</svg>
EOF

# 3. -add and -add -json
"$ZIG_BIN" -add -id demo-app -name "Demo App" -price 15.99 -currency USD -cycle monthly -next 2027-01-15 -account user@example.com -icon icons/demo-app.svg >/dev/null
ok "-add with local SVG icon succeeds"

ADD_JSON="$("$ZIG_BIN" -add -id gym-pass -name "Gym Pass" -price 25.00 -currency USD -cycle days -every 30 -next 2027-01-20 -account work@example.com -icon "" -json)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "add"
assert d["subscription"]["id"] == "gym-pass"
assert d["subscription"]["intervalDays"] == 30
' "$ADD_JSON" && ok "-add -json returns expected payload" || fail "-add -json unexpected payload: $ADD_JSON"

# 4. -list, -list -json, -list -month, -list -account
LIST_TXT="$("$ZIG_BIN" -list)"
[[ "$LIST_TXT" == *"Upcoming"* ]] && ok "-list outputs text" || fail "-list missing Upcoming"

LIST_JSON="$("$ZIG_BIN" -list -month 2027-01 -account user -json)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["month"] == "2027-01"
assert d["account"] == "user@example.com"
ids = [x["id"] for x in d["upcoming"] + d["paid"]]
assert ids == ["demo-app"], f"unexpected ids: {ids}"
' "$LIST_JSON" && ok "-list -month -account -json filters accurately" || fail "-list -month -account -json unexpected: $LIST_JSON"

# 5. -set and -set -json
"$ZIG_BIN" -set -id demo-app -price 16.50 >/dev/null
ok "-set updates price"

SET_JSON="$("$ZIG_BIN" -set -id demo-app -name "Demo App Plus" -json)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "set"
assert d["subscription"]["name"] == "Demo App Plus"
assert abs(d["subscription"]["price"] - 16.5) < 1e-9
' "$SET_JSON" && ok "-set -json returns updated row" || fail "-set -json unexpected: $SET_JSON"

# 6. -due, -due -json, -due -date
"$ZIG_BIN" -due >/dev/null
ok "-due succeeds"

DUE_JSON="$("$ZIG_BIN" -due -date 2027-01-14 -json)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert len(d["today"]) == 0
assert [x["id"] for x in d["tomorrow"]] == ["demo-app"]
' "$DUE_JSON" && ok "-due -date -json matches tomorrow charge" || fail "-due -date -json unexpected: $DUE_JSON"

# 7. -html -o <tmp>/page.html
HTML_OUT="$TMPDIR_ROOT/page.html"
"$ZIG_BIN" -html -month 2027-01 -today 2027-01-14 -highlight demo-app -o "$HTML_OUT" >/dev/null
if [[ -f "$HTML_OUT" ]]; then
  ok "-html creates output file"
else
  fail "-html did not create $HTML_OUT"
fi
grep -q "<style" "$HTML_OUT" && ok "-html contains <style>" || fail "-html missing <style>"
grep -q "data:image/" "$HTML_OUT" && ok "-html embeds data:image/ icon" || fail "-html missing data:image/"
if grep -qi "<script" "$HTML_OUT"; then
  fail "-html unexpectedly contains <script>"
else
  ok "-html contains no <script>"
fi

# 8. -shot -o <tmp>/shot.png
SHOT_OUT="$TMPDIR_ROOT/shot.png"
"$ZIG_BIN" -shot -month 2027-01 -today 2027-01-14 -highlight demo-app -o "$SHOT_OUT" >/dev/null
if [[ -f "$SHOT_OUT" ]]; then
  python3 - "$SHOT_OUT" <<'PY' && ok "-shot produces valid PNG >= 2560x1600" || fail "-shot PNG invalid or too small"
import struct, sys
with open(sys.argv[1], "rb") as f:
    data = f.read(24)
assert len(data) == 24, "file too short"
assert data[:8] == b"\x89PNG\r\n\x1a\n", "bad PNG signature"
assert data[12:16] == b"IHDR", "missing IHDR"
w, h = struct.unpack(">II", data[16:24])
assert w >= 2560 and h >= 1600, f"dimensions too small: {w}x{h}"
print(f"PNG dimensions: {w}x{h}")
PY
else
  fail "-shot did not create $SHOT_OUT"
fi

# 9. -rm and -rm -json
"$ZIG_BIN" -rm -id gym-pass >/dev/null
ok "-rm deletes row"

RM_JSON="$("$ZIG_BIN" -rm -id demo-app -json)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "rm"
assert d["removed"]["id"] == "demo-app"
' "$RM_JSON" && ok "-rm -json returns removed row" || fail "-rm -json unexpected: $RM_JSON"

# 10. Error cases (exit 1 + single 'Error: ' line on stderr)
assert_error "unknown flag" -bogus
assert_error "duplicate flag" -list -month 2027-01 -month 2027-02
assert_error "missing action"
assert_error "multiple actions" -list -due
assert_error "invalid date" -due -date 2027-02-30
assert_error "invalid price" -add -id bad-price -name "Bad" -price abc -cycle monthly -next 2027-01-10 -account user@example.com -icon ""
assert_error "unknown account" -list -account nobody@example.com
assert_error "unknown highlight" -shot -highlight nonexistent -o "$TMPDIR_ROOT/bad.png"
assert_error "unknown id on -set" -set -id nonexistent -price 1.00
assert_error "unknown id on -rm" -rm -id nonexistent
assert_error "unknown id on -icon" -icon -id nonexistent

# Duplicate id on -add
"$ZIG_BIN" -add -id dup-check -name "Dup" -price 5.00 -currency USD -cycle monthly -next 2027-01-05 -account user@example.com -icon "" >/dev/null
assert_error "duplicate id on -add" -add -id dup-check -name "Dup 2" -price 6.00 -currency USD -cycle monthly -next 2027-01-06 -account user@example.com -icon ""

# 11. Concurrent-add race (20 parallel writers)
PIDS=()
RCS=()
RACE_DIR="$TMPDIR_ROOT/race"
mkdir -p "$RACE_DIR"
for i in $(seq 1 20); do
  (
    "$ZIG_BIN" -add -id "race-$i" -name "Race $i" -price "$i.00" -currency USD -cycle monthly -next 2027-02-01 -account user@example.com -icon "" >/dev/null 2>"$RACE_DIR/err-$i"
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

python3 - "$DATA_FILE" <<'PY' && ok "all 20 concurrent rows exist in subscriptions.json" || fail "concurrent race rows missing"
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    rows = json.load(f)
ids = {r["id"] for r in rows}
expected = {f"race-{i}" for i in range(1, 21)}
missing = sorted(expected - ids)
assert not missing, f"missing rows: {missing}"
PY

if [[ -e "$DATA_FILE.lock" ]]; then
  fail "stale lock file left behind: $DATA_FILE.lock"
else
  ok "no leftover lock file after concurrent race"
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
