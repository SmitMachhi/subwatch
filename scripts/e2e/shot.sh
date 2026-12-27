# Group 6: -shot dimensions, tall viewport expansion, and bad browser errors.

test_shot_basic() {
  local html_dir="$1" shot_out="$TMPDIR_ROOT/shot.png" dims
  "$ZIG_BIN" -shot -month 2026-12 -today 2026-12-10 -highlight svc-light -data "$html_dir/subscriptions.json" -o "$shot_out" >/dev/null
  if [[ -f "$shot_out" ]] && dims="$(check_png_dims "$shot_out" 2560 1600)"; then
    ok "-shot produces valid PNG ($dims)"
  else
    fail "-shot PNG missing, invalid, or unexpected dimensions"
  fi
}

test_shot_tall() {
  local tall_data="$TMPDIR_ROOT/tall.json" tall_out="$TMPDIR_ROOT/tall.png" tdims
  python3 - "$tall_data" <<'PY'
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
  "$ZIG_BIN" -shot -month 2026-12 -today 2026-12-01 -data "$tall_data" -o "$tall_out" >/dev/null
  if [[ -f "$tall_out" ]] && tdims="$(check_png_dims "$tall_out" 2560 2600)"; then
    ok "-shot tall month expands height ($tdims)"
  else
    fail "-shot tall month PNG missing or did not expand"
  fi
}

test_shot_bad_browser() {
  local html_dir="$1"
  assert_error "-shot with nonexistent -browser fails cleanly" \
    -shot -browser /nonexistent-browser-xyz -data "$html_dir/subscriptions.json" -o "$TMPDIR_ROOT/no-browser.png"

  SUBWATCH_BROWSER=/nonexistent-browser-xyz assert_error "-shot with nonexistent SUBWATCH_BROWSER fails cleanly" \
    -shot -data "$html_dir/subscriptions.json" -o "$TMPDIR_ROOT/no-browser-env.png"
}

run_shot_group() {
  local html_dir="$1"
  test_shot_basic "$html_dir"
  test_shot_tall
  test_shot_bad_browser "$html_dir"
}
