# Group 4: Lock storm, stale dead PID recovery, aged corrupt recovery, timeouts.

test_concurrent_adds() {
  local race_dir="$TMPDIR_ROOT/race" i pid rc race_ok=1
  local pids=()
  mkdir -p "$race_dir"
  for i in $(seq 1 20); do
    (
      "$ZIG_BIN" -add -id "race-$i" -name "Race $i" -price "$i.00" -currency USD -cycle monthly -next 2027-02-01 -account alice@example.com -icon "" >/dev/null 2>"$race_dir/err-$i"
      echo $? >"$race_dir/rc-$i"
    ) &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid"
  done

  for i in $(seq 1 20); do
    rc="$(cat "$race_dir/rc-$i")"
    if [[ "$rc" -ne 0 ]]; then
      fail "concurrent -add race-$i exited $rc: $(cat "$race_dir/err-$i")"
      race_ok=0
    fi
  done
  if [[ "$race_ok" -eq 1 ]]; then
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
}

test_stale_and_corrupt_recovery() {
  local lock_data="$1" lock_file="$1.lock" dead_pid
  (exit 0) &
  dead_pid=$!
  wait "$dead_pid"
  printf '{"pid":%d,"time":"2020-01-01T00:00:00.000Z"}\n' "$dead_pid" > "$lock_file"
  "$ZIG_BIN" -add -id stale-ok -name "Stale Recovered" -price 9.99 -currency USD -cycle monthly -next 2027-03-01 -account alice@example.com -icon "" -data "$lock_data" >/dev/null
  if [[ ! -e "$lock_file" ]]; then
    ok "stale dead-PID lock recovered and cleaned up"
  else
    fail "stale dead-PID lock file still present"
  fi

  # Corrupt lock aged > 10s (default_corrupt_stale_ms = 10000ms) is recovered.
  printf '{corrupt' > "$lock_file"
  touch -d '15 seconds ago' "$lock_file"
  "$ZIG_BIN" -add -id corrupt-ok -name "Corrupt Recovered" -price 10.00 -currency USD -cycle monthly -next 2027-03-02 -account alice@example.com -icon "" -data "$lock_data" >/dev/null
  if [[ ! -e "$lock_file" ]]; then
    ok "aged corrupt lock recovered and cleaned up"
  else
    fail "aged corrupt lock file still present"
  fi
}

test_live_and_fresh_corrupt_timeout() {
  local lock_data="$1" lock_file="$1.lock" now_iso before_data after_data
  sleep 30 &
  SLEEPER_PID=$!
  now_iso="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"
  printf '{"pid":%d,"time":"%s"}\n' "$SLEEPER_PID" "$now_iso" > "$lock_file"
  before_data="$(sha256sum "$lock_data" | awk '{print $1}')"
  assert_error_contains "live-PID lock times out cleanly" "held by pid $SLEEPER_PID" \
    -add -id blocked-live -name "Blocked" -price 5.00 -currency USD -cycle monthly -next 2027-03-03 -account alice@example.com -icon "" -data "$lock_data"
  after_data="$(sha256sum "$lock_data" | awk '{print $1}')"
  assert_eq "live-PID lock leaves data file untouched" "$before_data" "$after_data"
  if [[ -f "$lock_file" ]] && grep -q "\"pid\":$SLEEPER_PID" "$lock_file"; then
    ok "live-PID lock was not stolen"
  else
    fail "live-PID lock was modified or deleted"
  fi
  kill "$SLEEPER_PID" 2>/dev/null || true
  wait "$SLEEPER_PID" 2>/dev/null || true
  SLEEPER_PID=""
  rm -f "$lock_file"

  printf 'not-json' > "$lock_file"
  assert_error_contains "fresh corrupt lock times out cleanly" "unreadable or corrupt" \
    -add -id blocked-corrupt -name "Blocked Corrupt" -price 5.00 -currency USD -cycle monthly -next 2027-03-04 -account alice@example.com -icon "" -data "$lock_data"
  rm -f "$lock_file"
}

run_locking_group() {
  local lock_dir="$TMPDIR_ROOT/locks"
  local lock_data="$lock_dir/subscriptions.json"
  test_concurrent_adds
  mkdir -p "$lock_dir"
  printf '[]\n' > "$lock_data"
  test_stale_and_corrupt_recovery "$lock_data"
  test_live_and_fresh_corrupt_timeout "$lock_data"
}
