# Group 2b: Report rounding, subtotals, paid/upcoming boundary, currency, accounts.

test_report_rounding_and_boundary() {
  local report_file="$TMPDIR_ROOT/report.json"
  cat > "$report_file" <<'EOF'
[
  {"id":"past","name":"zeta","price":10.10,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-05","account":"user@one.test"},
  {"id":"today_b","name":"Beta","price":20.20,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","account":"user@one.test"},
  {"id":"today_a","name":"beta","price":0.01,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","account":"user@two.test"},
  {"id":"later","name":"Alpha","price":30.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-20"},
  {"id":"yr_off","name":"Yearly Other","price":99.00,"currency":"USD","cycle":"yearly","nextCharge":"2026-01-15","account":"idle@one.test"}
]
EOF

  python3 - "$ZIG_BIN" "$report_file" <<'PY' && ok "list report: rounding, subtotals, No account, filtered empty subtotals, and html paid/upcoming boundary" || fail "list report assertions failed"
import json, subprocess, sys

zig_bin, report_file = sys.argv[1], sys.argv[2]

r = subprocess.run([zig_bin, "-list", "-month", "2026-12", "-data", report_file, "-json"], capture_output=True, text=True, check=True)
d = json.loads(r.stdout)
assert d["currency"] == "USD"
assert abs(d["total"] - 60.31) < 1e-9, f"total={d['total']}"
assert [s["account"] for s in d["subtotals"]] == ["idle@one.test", "user@one.test", "user@two.test", None]
assert d["subtotals"][0]["total"] == 0
assert abs(d["subtotals"][1]["total"] - 30.3) < 1e-9
assert abs(d["subtotals"][2]["total"] - 0.01) < 1e-9
assert abs(d["subtotals"][3]["total"] - 30.0) < 1e-9

rf = subprocess.run([zig_bin, "-list", "-month", "2026-12", "-account", "USER@ONE.TEST", "-data", report_file, "-json"], capture_output=True, text=True, check=True)
df = json.loads(rf.stdout)
assert df["account"] == "user@one.test"
assert df["subtotals"] == []
assert sorted(x["id"] for x in (df["paid"] + df["upcoming"])) == ["past", "today_b"]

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
}

test_currency_empty_and_ambiguous() {
  local curr_dir="$TMPDIR_ROOT/curr" curr_txt empty_data empty_txt ambig_data
  mkdir -p "$curr_dir"
  cat > "$curr_dir/subscriptions.json" <<'EOF'
[
  {"id":"c-usd","name":"USD Item","price":1234.56,"currency":"USD","cycle":"monthly","nextCharge":"2027-03-10","account":"a@example.com"},
  {"id":"c-eur","name":"EUR Item","price":12.50,"currency":"EUR","cycle":"monthly","nextCharge":"2027-03-11","account":"a@example.com"},
  {"id":"c-gbp","name":"GBP Item","price":999.99,"currency":"GBP","cycle":"monthly","nextCharge":"2027-03-12","account":"a@example.com"},
  {"id":"c-jpy","name":"JPY Item","price":5000,"currency":"JPY","cycle":"monthly","nextCharge":"2027-03-13","account":"a@example.com"},
  {"id":"c-chf","name":"CHF Item","price":42.10,"currency":"CHF","cycle":"monthly","nextCharge":"2027-03-14","account":"a@example.com"},
  {"id":"c-xyz","name":"XYZ Item","price":1234567.89,"currency":"XYZ","cycle":"monthly","nextCharge":"2027-03-15","account":"a@example.com"}
]
EOF
  curr_txt="$("$ZIG_BIN" -list -month 2027-03 -data "$curr_dir/subscriptions.json")"
  assert_contains "currency format USD" "$curr_txt" '$1,234.56'
  assert_contains "currency format EUR" "$curr_txt" '€12.50'
  assert_contains "currency format GBP" "$curr_txt" '£999.99'
  assert_contains "currency format JPY" "$curr_txt" '¥5,000.00'
  assert_contains "currency format CHF" "$curr_txt" 'CHF 42.10'
  assert_contains "currency format fallback XYZ" "$curr_txt" 'XYZ 1,234,567.89'

  empty_data="$TMPDIR_ROOT/empty.json"
  printf '[]\n' > "$empty_data"
  empty_txt="$("$ZIG_BIN" -list -month 2027-03 -data "$empty_data")"
  assert_contains "empty -list shows Upcoming (0): none" "$empty_txt" "Upcoming (0): none"
  assert_contains "empty -list shows Paid (0): none" "$empty_txt" "Paid (0): none"

  ambig_data="$TMPDIR_ROOT/ambig.json"
  cat > "$ambig_data" <<'EOF'
[
  {"id":"a1","name":"One","price":10,"currency":"USD","cycle":"monthly","nextCharge":"2027-03-01","account":"alex@one.test"},
  {"id":"a2","name":"Two","price":10,"currency":"USD","cycle":"monthly","nextCharge":"2027-03-01","account":"alex@two.test"}
]
EOF
  assert_error_contains "ambiguous -account local part fails" "alex" -list -account alex -data "$ambig_data"
}

run_report_group() {
  test_report_rounding_and_boundary
  test_currency_empty_and_ambiguous
}
