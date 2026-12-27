# Group 2a: Recurrence clamping, leap years, century non-leap, weekly, and days.

write_recurrence_fixture() {
  cat > "$1" <<'EOF'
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
}

check_recurrence_matrix() {
  local rec_file="$1"
  python3 - "$ZIG_BIN" "$rec_file" <<'PY' && ok "recurrence suite: clamping, leap years, 2100 non-leap, weekly, days, backward projection" || fail "recurrence suite failed"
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
assert dates_for("2100-02", "m-31") == ["2100-02-28"]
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
assert dates_for("2020-02", "y-29") == ["2020-02-29"]
assert dates_for("2021-02", "y-29") == ["2021-02-28"]

# Weekly forward, backward, and year boundary (2026-12-30 -> 2027-01-06).
assert dates_for("2027-02", "wk-wed") == ["2027-02-03", "2027-02-10", "2027-02-17", "2027-02-24"]
assert dates_for("2027-03", "wk-wed") == ["2027-03-03", "2027-03-10", "2027-03-17", "2027-03-24", "2027-03-31"]
assert dates_for("2027-04", "wk-wed") == ["2027-04-07", "2027-04-14", "2027-04-21", "2027-04-28"]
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
}

run_recurrence_group() {
  local rec_file="$TMPDIR_ROOT/recurrence.json"
  write_recurrence_fixture "$rec_file"
  check_recurrence_matrix "$rec_file"
}
