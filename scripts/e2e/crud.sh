# Group 1b: -list filtering, -set mutations, -due year boundary, -rm shared icon.

test_list_filtering() {
  local list_txt list_json list_all_json
  list_txt="$("$ZIG_BIN" -list -month 2027-01)"
  assert_contains "-list text contains Upcoming" "$list_txt" "Upcoming"

  list_json="$("$ZIG_BIN" -list -month 2027-01 -account alice -json)"
  python3 - "$list_json" <<'PY' && ok "-list -month -account (local part) -json filters accurately" || fail "-list filtered unexpected: $list_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["month"] == "2027-01"
assert d["account"] == "alice@example.com"
assert d["subtotals"] == []
ids = [x["id"] for x in d["upcoming"] + d["paid"]]
assert ids == ["demo-app"], f"unexpected ids: {ids}"
PY

  list_all_json="$("$ZIG_BIN" -list -month 2027-01 -account ALL -json)"
  python3 - "$list_all_json" <<'PY' && ok "-list -account ALL returns unfiltered subtotals" || fail "-list ALL unexpected: $list_all_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["account"] is None
assert len(d["subtotals"]) == 2
assert [s["account"] for s in d["subtotals"]] == ["alice@example.com", "bob@example.com"]
PY
}

test_set_and_due() {
  local set_json due_json due_txt
  assert_error "-set rejects -every when cycle is not days" \
    -set -id shared-a -cycle monthly -every 7

  set_json="$("$ZIG_BIN" -set -id shared-a -cycle monthly -name "Shared A Monthly" -price 16.50 -icon "" -json)"
  python3 - "$set_json" <<'PY' && ok "-set clears intervalDays and icon when switching cycle to monthly" || fail "-set unexpected: $set_json"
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

  "$ZIG_BIN" -set -id shared-a -icon icons/shared-app.png >/dev/null
  "$ZIG_BIN" -add -id ny-plan -name "NewYear Plan" -price 99.00 -currency USD -cycle yearly -next 2026-01-01 -account alice@example.com -icon "" >/dev/null
  "$ZIG_BIN" -add -id dec-end-z -name "Zulu" -price 15.00 -currency USD -cycle monthly -next 2026-12-31 -account alice@example.com -icon "" >/dev/null
  "$ZIG_BIN" -add -id dec-end-a -name "Alpha" -price 5.00 -currency USD -cycle monthly -next 2026-12-31 -account alice@example.com -icon "" >/dev/null

  due_json="$("$ZIG_BIN" -due -date 2026-12-31 -json)"
  python3 - "$due_json" <<'PY' && ok "-due crosses year boundary and sorts by name" || fail "-due year-boundary unexpected: $due_json"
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

  due_txt="$("$ZIG_BIN" -due -date 2027-06-05)"
  assert_contains "-due text shows empty Today marker" "$due_txt" "Today (2027-06-05): none"
  assert_contains "-due text shows empty Tomorrow marker" "$due_txt" "Tomorrow (2027-06-06): none"
}

test_rm_shared_icon() {
  local rm1_json rm2_json
  rm1_json="$("$ZIG_BIN" -rm -id shared-a -json)"
  python3 - "$rm1_json" <<'PY' && ok "-rm first row keeps shared PNG icon" || fail "-rm shared-a unexpected: $rm1_json"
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

  rm2_json="$("$ZIG_BIN" -rm -id shared-b -json)"
  python3 - "$rm2_json" <<'PY' && ok "-rm last row deletes unreferenced PNG icon" || fail "-rm shared-b unexpected: $rm2_json"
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
}

run_crud_group() {
  test_list_filtering
  test_set_and_due
  test_rm_shared_icon
}
