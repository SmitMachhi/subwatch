# Group 1c: -due reminders, config.json remind, overrides, boundaries, sorting.

setup_due_fixture() {
  DUE_DIR="$TMPDIR_ROOT/due-test"
  DUE_DATA="$DUE_DIR/subscriptions.json"
  DUE_CFG="$DUE_DIR/config.json"
  mkdir -p "$DUE_DIR"
  cat > "$DUE_DATA" <<'EOF'
[
  {"id":"dec-end-z","name":"Zulu","price":15.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-31","account":"alice@example.com"},
  {"id":"dec-end-a","name":"Alpha","price":5.00,"currency":"CAD","cycle":"monthly","nextCharge":"2026-12-31","account":"alice@example.com"},
  {"id":"dec-end-b","name":"alpha","price":6.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-31","account":"bob@example.com"},
  {"id":"ny-plan","name":"NewYear Plan","price":99.00,"currency":"USD","cycle":"yearly","nextCharge":"2026-01-01","account":"alice@example.com"},
  {"id":"no-acct-28","name":"Plain28","price":12.00,"currency":"USD","cycle":"yearly","nextCharge":"2027-02-28"},
  {"id":"feb-leap","name":"LeapDay","price":20.00,"currency":"USD","cycle":"yearly","nextCharge":"2028-02-29","account":"bob@example.com"},
  {"id":"feb-first","name":"FebFirst","price":8.00,"currency":"USD","cycle":"yearly","nextCharge":"2027-02-01","account":"alice@example.com"},
  {"id":"week-sub","name":"Weekly","price":3.50,"currency":"CAD","cycle":"weekly","nextCharge":"2027-01-06","account":"bob@example.com"}
]
EOF
}

_due_py() {
  local label="$1" json_out="$2" expr="$3"
  python3 - "$json_out" "$expr" <<'PY' && ok "$label" || fail "$label unexpected: $json_out"
import json, sys
d = json.loads(sys.argv[1])
assert eval(sys.argv[2], {"d": d}), f"failed: {sys.argv[2]}"
PY
}

test_due_defaults_and_config() {
  local out txt expected_txt
  rm -f "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2026-12-31 -data "$DUE_DATA" -json)"
  _due_py "-due default [0,1] shape/keys" "$out" \
    'set(d)=={"date","remind","alerts"} and d["date"]=="2026-12-31" and d["remind"]==[0,1] and all(set(x)=={"id","name","price","currency","date","daysUntil","account"} for x in d["alerts"])'
  _due_py "-due default currencies and sort" "$out" \
    '[(x["id"],x["date"],x["daysUntil"],x["currency"]) for x in d["alerts"]]==[("dec-end-b","2026-12-31",0,"USD"),("dec-end-a","2026-12-31",0,"CAD"),("dec-end-z","2026-12-31",0,"USD"),("ny-plan","2027-01-01",1,"USD")]'
  txt="$("$ZIG_BIN" -due -date 2026-12-31 -data "$DUE_DATA")"
  expected_txt="$(printf '%s\n' \
    $'dec-end-b\talpha charges $6.00 today (Thu Dec 31) on bob@example.com' \
    $'dec-end-a\tAlpha charges $5.00 today (Thu Dec 31) on alice@example.com' \
    $'dec-end-z\tZulu charges $15.00 today (Thu Dec 31) on alice@example.com' \
    $'ny-plan\tNewYear Plan charges $99.00 tomorrow (Fri Jan 1) on alice@example.com')"
  assert_eq "-due default plain TSV matches exact lines" "$expected_txt" "$txt"

  printf '{"remind":null}\n' > "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2026-12-31 -data "$DUE_DATA" -json)"
  _due_py "-due config remind null defaults to [0,1]" "$out" 'd["remind"]==[0,1] and len(d["alerts"])==4'

  printf '{"remind":[7]}\n' > "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2027-01-06 -data "$DUE_DATA" -json)"
  _due_py "-due config remind [7] filters to +7 days" "$out" \
    'd["remind"]==[7] and [(x["id"],x["date"],x["daysUntil"]) for x in d["alerts"]]==[("week-sub","2027-01-13",7)]'
  txt="$("$ZIG_BIN" -due -date 2027-01-06 -data "$DUE_DATA")"
  assert_eq "-due text shows exact in 7 days TSV line" \
    $'week-sub\tWeekly charges $3.50 in 7 days (Wed Jan 13) on bob@example.com' "$txt"

  printf '{"remind":[7,0,7]}\n' > "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2027-01-06 -data "$DUE_DATA" -json)"
  _due_py "-due config [7,0,7] sorts, dedupes, weekly 0 and 7" "$out" \
    'd["remind"]==[0,7] and [(x["id"],x["daysUntil"]) for x in d["alerts"]]==[("week-sub",0),("week-sub",7)]'

  printf '{"remind":[]}\n' > "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2026-12-31 -data "$DUE_DATA" -json)"
  _due_py "-due config remind [] disables alerts" "$out" 'd["remind"]==[] and d["alerts"]==[]'
  txt="$("$ZIG_BIN" -due -date 2026-12-31 -data "$DUE_DATA")"
  assert_eq "-due text is empty when config remind []" "" "$txt"
  txt="$("$ZIG_BIN" -due -date 2027-01-10 -remind 0,1 -data "$DUE_DATA")"
  assert_eq "-due text is empty when no charges due" "" "$txt"
}

test_due_override_and_account() {
  local out txt
  printf '{"remind":[7]}\n' > "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2026-12-31 -remind 0,1,7 -data "$DUE_DATA" -json)"
  _due_py "-due -remind 0,1,7 overrides config [7]" "$out" 'd["remind"]==[0,1,7] and len(d["alerts"])==4'
  out="$("$ZIG_BIN" -due -date 2027-01-06 -remind 7,1,7 -data "$DUE_DATA" -json)"
  _due_py "-due -remind 7,1,7 sorts and dedupes" "$out" \
    'd["remind"]==[1,7] and [(x["id"],x["daysUntil"]) for x in d["alerts"]]==[("week-sub",7)]'

  printf '{"remind":[0,1]}\n' > "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2026-12-31 -remind "" -data "$DUE_DATA" -json)"
  _due_py "-due -remind empty disables alerts" "$out" 'd["remind"]==[] and d["alerts"]==[]'
  txt="$("$ZIG_BIN" -due -date 2026-12-31 -remind "" -data "$DUE_DATA")"
  assert_eq "-due text is empty when -remind empty" "" "$txt"

  out="$("$ZIG_BIN" -due -date 2026-12-31 -account alice -data "$DUE_DATA" -json)"
  _due_py "-due -account local part filters" "$out" '[x["id"] for x in d["alerts"]]==["dec-end-a","dec-end-z","ny-plan"]'
  out="$("$ZIG_BIN" -due -date 2026-12-31 -account bob@example.com -data "$DUE_DATA" -json)"
  _due_py "-due -account full email filters" "$out" '[x["id"] for x in d["alerts"]]==["dec-end-b"]'
  out="$("$ZIG_BIN" -due -date 2026-12-31 -account all -data "$DUE_DATA" -json)"
  _due_py "-due -account all keeps all alerts" "$out" '[x["id"] for x in d["alerts"]]==["dec-end-b","dec-end-a","dec-end-z","ny-plan"]'
  txt="$("$ZIG_BIN" -due -date 2026-12-31 -account bob@example.com -data "$DUE_DATA")"
  assert_eq "-due text supports -account filter" \
    $'dec-end-b\talpha charges $6.00 today (Thu Dec 31) on bob@example.com' "$txt"
  local rc=0
  set +e
  txt="$("$ZIG_BIN" -due -date 2027-02-01 -remind 0 -account bob@example.com -data "$DUE_DATA")"
  rc=$?
  set -e
  assert_eq "-due text exits 0 when known -account has zero alerts" "0" "$rc"
  assert_eq "-due text is empty when known -account has zero alerts" "" "$txt"
}

test_due_boundaries_and_sort() {
  local out
  rm -f "$DUE_CFG"
  out="$("$ZIG_BIN" -due -date 2027-01-29 -remind 0,3 -data "$DUE_DATA" -json)"
  _due_py "-due crosses month boundary with daysUntil 3" "$out" \
    '[(x["id"],x["date"],x["daysUntil"]) for x in d["alerts"]]==[("feb-first","2027-02-01",3)]'

  out="$("$ZIG_BIN" -due -date 2027-02-28 -remind 0 -data "$DUE_DATA" -json)"
  _due_py "-due clamps Jan 31 and Feb 29 to Feb 28 and null account" "$out" \
    '[(x["id"],x["account"]) for x in d["alerts"]]==[("dec-end-b","bob@example.com"),("dec-end-a","alice@example.com"),("feb-leap","bob@example.com"),("no-acct-28",None),("dec-end-z","alice@example.com")]'

  out="$("$ZIG_BIN" -due -date 2028-02-28 -remind 0,1 -data "$DUE_DATA" -json)"
  _due_py "-due handles leap year 2028-02-29" "$out" \
    '[(x["id"],x["date"],x["daysUntil"]) for x in d["alerts"]]==[("no-acct-28","2028-02-28",0),("dec-end-b","2028-02-29",1),("dec-end-a","2028-02-29",1),("feb-leap","2028-02-29",1),("dec-end-z","2028-02-29",1)]'

  out="$("$ZIG_BIN" -due -date 2026-12-30 -remind 1,2 -data "$DUE_DATA" -json)"
  _due_py "-due crosses year boundary daysUntil 1 and 2" "$out" \
    '[(x["id"],x["date"],x["daysUntil"]) for x in d["alerts"]]==[("dec-end-b","2026-12-31",1),("dec-end-a","2026-12-31",1),("dec-end-z","2026-12-31",1),("ny-plan","2027-01-01",2)]'

  out="$("$ZIG_BIN" -due -date 2027-02-28 -remind 365 -data "$DUE_DATA" -json)"
  _due_py "-due handles remind 365 across leap year" "$out" \
    '[(x["id"],x["date"],x["daysUntil"]) for x in d["alerts"]]==[("no-acct-28","2028-02-28",365)]'
}

test_due_days_and_id_tiebreak() {
  local extra="$DUE_DIR/extra.json" out
  rm -f "$DUE_CFG"
  printf '[]\n' > "$extra"
  "$ZIG_BIN" -add -id "TIE-b" -name "Twin" -price 4.00 -currency USD -cycle yearly -next 2027-06-15 -account alice@example.com -icon "" -data "$extra" >/dev/null
  "$ZIG_BIN" -add -id "tie-a" -name "Twin" -price 4.00 -currency USD -cycle yearly -next 2027-06-15 -account alice@example.com -icon "" -data "$extra" >/dev/null
  "$ZIG_BIN" -add -id "day-10" -name "TenDay" -price 7.00 -currency USD -cycle days -every 10 -next 2027-06-05 -account alice@example.com -icon "" -data "$extra" >/dev/null

  out="$("$ZIG_BIN" -due -date 2027-06-15 -remind 0,1,10,12 -data "$extra" -json)"
  _due_py "-due id tie-break CI and -cycle days -every 10" "$out" \
    '[(x["id"],x["date"],x["daysUntil"]) for x in d["alerts"]]==[("day-10","2027-06-15",0),("tie-a","2027-06-15",0),("TIE-b","2027-06-15",0),("day-10","2027-06-25",10)]'
}

run_due_group() {
  setup_due_fixture
  test_due_defaults_and_config
  test_due_override_and_account
  test_due_boundaries_and_sort
  test_due_days_and_id_tiebreak
}
