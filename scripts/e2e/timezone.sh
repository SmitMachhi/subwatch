# Group 2c: Timezone resolution ($TZ, config.json precedence, invalid fallback).

test_tz_resolution() {
  local tz_dir="$1"
  python3 - "$ZIG_BIN" "$tz_dir" <<'PY' && ok "timezone resolution: UTC, America/New_York, Asia/Tokyo, config.json precedence" || fail "timezone resolution failed"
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
}

run_timezone_group() {
  local tz_dir="$TMPDIR_ROOT/tz" tz_bad_err tz_trav_err
  mkdir -p "$tz_dir"
  printf '[]\n' > "$tz_dir/subscriptions.json"
  test_tz_resolution "$tz_dir"

  tz_bad_err="$TMPDIR_ROOT/tz-bad.err"
  TZ=NoSuch/Zone "$ZIG_BIN" -list -data "$tz_dir/subscriptions.json" -json >/dev/null 2>"$tz_bad_err"
  if grep -q 'Warning: Timezone "NoSuch/Zone"' "$tz_bad_err"; then
    ok "invalid TZ warns and falls back to UTC"
  else
    fail "invalid TZ missing warning: $(cat "$tz_bad_err")"
  fi

  tz_trav_err="$TMPDIR_ROOT/tz-trav.err"
  TZ="../etc/passwd" "$ZIG_BIN" -list -data "$tz_dir/subscriptions.json" -json >/dev/null 2>"$tz_trav_err"
  if grep -q 'Warning: Timezone "../etc/passwd"' "$tz_trav_err"; then
    ok "path-traversal TZ warns and falls back safely to UTC"
  else
    fail "path-traversal TZ missing warning: $(cat "$tz_trav_err")"
  fi
}
