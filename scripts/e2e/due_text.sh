# Group 1d: Plain TSV -due formatting, empty 0-byte contract, and jq-less POSIX routine.

setup_due_text_fixture() {
  DUE_TXT_DIR="$TMPDIR_ROOT/due-text-test"
  DUE_TXT_DATA="$DUE_TXT_DIR/subscriptions.json"
  DUE_TXT_CFG="$DUE_TXT_DIR/config.json"
  mkdir -p "$DUE_TXT_DIR"
  cat > "$DUE_TXT_DATA" <<'EOF'
[
  {"id":"usd-whole","name":"Whole","price":10,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14","account":"alice@example.com"},
  {"id":"usd-one","name":"OneDec","price":12.5,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14","account":"bob@example.com"},
  {"id":"usd-two","name":"TwoDec","price":158.19,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14"},
  {"id":"eur-plan","name":"EuroPlan","price":19,"currency":"EUR","cycle":"monthly","nextCharge":"2027-01-15","account":"alice@example.com"},
  {"id":"gbp-plan","name":"BritPlan","price":7.5,"currency":"GBP","cycle":"monthly","nextCharge":"2027-01-15","account":"bob@example.com"},
  {"id":"jpy-plan","name":"YenPlan","price":1200,"currency":"JPY","cycle":"monthly","nextCharge":"2027-01-21","account":"alice@example.com"},
  {"id":"sek-plan","name":"Kronor","price":45.2,"currency":"SEK","cycle":"monthly","nextCharge":"2027-01-21","account":"bob@example.com"},
  {"id":"tie-z","name":"SameName","price":3,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14","account":"alice@example.com"},
  {"id":"tie-a","name":"samename","price":3,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14","account":"alice@example.com"},
  {"id":"alice-only","name":"AliceOnly","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-18","account":"alice@example.com"}
]
EOF
}

_assert_due_zero_bytes() {
  local label="$1"
  shift
  local out_file="$TMPDIR_ROOT/due-empty.out" size rc
  set +e
  "$ZIG_BIN" "$@" >"$out_file"
  rc=$?
  set -e
  size="$(wc -c <"$out_file" | tr -d ' ')"
  if [[ "$rc" -eq 0 && "$size" -eq 0 ]]; then
    ok "$label"
  else
    fail "$label (rc=$rc, bytes=$size)"
  fi
}

test_due_text_empty_bytes() {
  rm -f "$DUE_TXT_CFG"
  _assert_due_zero_bytes "-due plain 0 bytes when no charges due" \
    -due -date 2027-01-10 -remind 0,1 -data "$DUE_TXT_DATA"
  _assert_due_zero_bytes "-due plain 0 bytes when -remind empty" \
    -due -date 2027-01-14 -remind "" -data "$DUE_TXT_DATA"
  _assert_due_zero_bytes "-due plain 0 bytes when known -account has zero alerts" \
    -due -date 2027-01-18 -remind 0 -account bob@example.com -data "$DUE_TXT_DATA"
  local alice_hit
  alice_hit="$("$ZIG_BIN" -due -date 2027-01-18 -remind 0 -account alice@example.com -data "$DUE_TXT_DATA")"
  assert_eq "-due plain non-empty for other account on same date" \
    $'alice-only\tAliceOnly charges $5.00 today (Mon Jan 18) on alice@example.com' "$alice_hit"

  printf '{"remind":[]}\n' > "$DUE_TXT_CFG"
  _assert_due_zero_bytes "-due plain 0 bytes when config remind []" \
    -due -date 2027-01-14 -data "$DUE_TXT_DATA"
  rm -f "$DUE_TXT_CFG"
}

test_due_text_prices_and_order() {
  local actual expected
  actual="$("$ZIG_BIN" -due -date 2027-01-14 -remind 0,1,7 -data "$DUE_TXT_DATA")"
  expected="$(printf '%s\n' \
    $'usd-one\tOneDec charges $12.50 today (Thu Jan 14) on bob@example.com' \
    $'tie-a\tsamename charges $3.00 today (Thu Jan 14) on alice@example.com' \
    $'tie-z\tSameName charges $3.00 today (Thu Jan 14) on alice@example.com' \
    $'usd-two\tTwoDec charges $158.19 today (Thu Jan 14)' \
    $'usd-whole\tWhole charges $10.00 today (Thu Jan 14) on alice@example.com' \
    $'gbp-plan\tBritPlan charges £7.50 tomorrow (Fri Jan 15) on bob@example.com' \
    $'eur-plan\tEuroPlan charges €19.00 tomorrow (Fri Jan 15) on alice@example.com' \
    $'sek-plan\tKronor charges SEK 45.20 in 7 days (Thu Jan 21) on bob@example.com' \
    $'jpy-plan\tYenPlan charges ¥1,200.00 in 7 days (Thu Jan 21) on alice@example.com')"
  assert_eq "-due plain formats prices, currencies, null account, dates, and sort order" "$expected" "$actual"
}

test_due_text_tsv_and_account_filter() {
  local out_file="$TMPDIR_ROOT/due-alice.tsv" id line count=0 ids=""
  "$ZIG_BIN" -due -date 2027-01-14 -remind 0,1,7 -account alice -data "$DUE_TXT_DATA" >"$out_file"
  while IFS=$'\t' read -r id line; do
    count=$((count + 1))
    ids="${ids}${ids:+,}${id}"
    if [[ "$line" != *" on alice@example.com" ]]; then
      fail "-due plain -account alice leaked non-alice line: $line"
      return
    fi
  done <"$out_file"
  assert_eq "-due plain -account alice row count" "5" "$count"
  assert_eq "-due plain -account alice IDs soonest-first" "tie-a,tie-z,usd-whole,eur-plan,jpy-plan" "$ids"
}

_find_e2e_browser() {
  local candidate
  for candidate in "${SUBWATCH_BROWSER:-}" google-chrome google-chrome-stable chromium chromium-browser; do
    [[ -n "$candidate" ]] || continue
    if command -v "$candidate" >/dev/null 2>&1; then
      command -v "$candidate"
      return 0
    fi
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

test_due_text_sanitize_tab_newline() {
  local san_data="$DUE_TXT_DIR/sanitize.json" out tabs expected
  cat > "$san_data" <<'EOF'
[
  {"id":"tab-nl","name":"Tab\tName\nHere","price":9.5,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14","account":"alice@example.com"}
]
EOF
  out="$("$ZIG_BIN" -due -date 2027-01-14 -remind 0 -data "$san_data")"
  expected=$'tab-nl\tTab Name Here charges $9.50 today (Thu Jan 14) on alice@example.com'
  assert_eq "-due plain sanitizes tab and newline in name" "$expected" "$out"
  tabs="$(printf '%s' "$out" | tr -cd '\t' | wc -c | tr -d ' ')"
  assert_eq "-due plain sanitized line has exactly 1 tab" "1" "$tabs"
}

_verify_posix_shots() {
  local shot_dir="$1" id png dims
  for id in pos-today pos-tmrw; do
    png="$shot_dir/subwatch-$id.png"
    if [[ -f "$png" ]] && dims="$(check_png_dims "$png" 2560 1600)"; then
      ok "posix no-jq routine generated valid PNG for $id ($dims)"
    else
      fail "posix no-jq routine PNG missing or invalid for $id"
    fi
  done
}

_write_browser_wrapper() {
  local wrap_path="$1" browser_path="$2" q_path q_browser
  q_path="'${PATH//\'/\'\\\'\'}'"
  q_browser="'${browser_path//\'/\'\\\'\'}'"
  printf '#!/bin/sh\nPATH=%s exec %s "$@"\n' "$q_path" "$q_browser" > "$wrap_path"
  chmod +x "$wrap_path"
}

test_due_text_posix_no_jq() {
  local posix_root="$TMPDIR_ROOT/posix-no-jq" browser_path expected actual printf_bin
  local minimal_bin="$posix_root/bin" posix_xdg="$posix_root/xdg"
  local shot_dir="$posix_root/shots" out_log="$posix_root/alerts.log"
  local browser_wrap="$posix_root/browser-wrap.sh"
  mkdir -p "$minimal_bin" "$posix_xdg/subwatch" "$shot_dir"

  cat > "$posix_xdg/subwatch/subscriptions.json" <<'EOF'
[
  {"id":"pos-today","name":"TodaySvc","price":10,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-14","account":"alice@example.com"},
  {"id":"pos-tmrw","name":"TomorrowSvc","price":19.5,"currency":"EUR","cycle":"monthly","nextCharge":"2027-01-15"}
]
EOF

  browser_path="$(_find_e2e_browser || true)"
  if [[ -z "$browser_path" ]]; then
    fail "posix no-jq test could not locate Chrome/Chromium"
    return
  fi
  _write_browser_wrapper "$browser_wrap" "$browser_path"
  ln -sf /bin/sh "$minimal_bin/sh"
  ln -sf "$ZIG_BIN" "$minimal_bin/subwatch"
  printf_bin="$(type -P printf || true)"
  [[ -n "$printf_bin" ]] && ln -sf "$printf_bin" "$minimal_bin/printf"

  PATH="$minimal_bin" XDG_DATA_HOME="$posix_xdg" SUBWATCH_BROWSER="$browser_wrap" SHOT_DIR="$shot_dir" \
    /bin/sh -eu -c '
      ! command -v jq >/dev/null 2>&1
      ! command -v python >/dev/null 2>&1
      ! command -v python3 >/dev/null 2>&1
      DUE=$(subwatch -due -date 2027-01-14 -remind 0,1)
      [ -n "$DUE" ] || exit 0
      TAB=$(printf "\t")
      printf "%s\n" "$DUE" | while IFS="$TAB" read -r id line; do
        subwatch -shot -highlight "$id" -o "$SHOT_DIR/subwatch-$id.png"
        printf "%s\n" "$line"
      done
    ' >"$out_log"

  actual="$(cat "$out_log")"
  expected="$(printf '%s\n' \
    "$shot_dir/subwatch-pos-today.png" \
    'TodaySvc charges $10.00 today (Thu Jan 14) on alice@example.com' \
    "$shot_dir/subwatch-pos-tmrw.png" \
    'TomorrowSvc charges €19.50 tomorrow (Fri Jan 15)')"
  assert_eq "posix no-jq routine prints shot paths and alerts in order" "$expected" "$actual"
  _verify_posix_shots "$shot_dir"
}

run_due_text_group() {
  setup_due_text_fixture
  test_due_text_empty_bytes
  test_due_text_prices_and_order
  test_due_text_tsv_and_account_filter
  test_due_text_sanitize_tab_newline
  test_due_text_posix_no_jq
}
