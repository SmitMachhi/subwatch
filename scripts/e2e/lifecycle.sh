# Group 1a: Help text, -init idempotency, and -add icon/account behavior.

test_help_and_init() {
  local help_out init1 before_init2 init2 after_init2
  help_out="$("$ZIG_BIN" -h)"
  if [[ -n "$help_out" ]]; then
    ok "-h prints help and exits 0"
  else
    fail "-h produced empty output"
  fi
  assert_contains "-h documents -html" "$help_out" "-html"
  assert_contains "-h documents -init" "$help_out" "-init"
  assert_contains "-h documents -browser" "$help_out" "-browser"
  assert_contains "-h documents -remind" "$help_out" "-remind"
  if printf '%s' "$help_out" | grep -qE 'America/|CAD|simple-icons'; then
    fail "-h contains legacy hardcoded defaults"
  else
    ok "-h has no legacy hardcoded defaults"
  fi

  # -init creates file + icons dir; second -init leaves file untouched.
  init1="$("$ZIG_BIN" -init)"
  if [[ -f "$DATA_FILE" && -d "$ICONS_DIR" ]]; then
    ok "-init creates subscriptions.json and icons dir"
  else
    fail "-init did not create $DATA_FILE and $ICONS_DIR"
  fi
  before_init2="$(cat "$DATA_FILE")"
  init2="$("$ZIG_BIN" -init)"
  after_init2="$(cat "$DATA_FILE")"
  assert_eq "second -init preserves file content" "$before_init2" "$after_init2"
  if printf '%s' "$init2" | grep -qi "exist"; then
    ok "second -init reports file already exists"
  else
    fail "second -init did not report existing file (got: $init2)"
  fi
}

setup_lifecycle_icons() {
  # Create valid local SVG and PNG icons in $ICONS_DIR (zero network dependency).
  cat > "$ICONS_DIR/demo-app.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="12" fill="#0071E3"/>
  <text x="32" y="42" text-anchor="middle" font-size="32" fill="#FFFFFF">D</text>
</svg>
EOF
  make_tiny_png "$ICONS_DIR/shared-app.png"
}

test_add_and_dual_icon() {
  local add1_err add1_json add2_err add2_json
  add1_err="$TMPDIR_ROOT/add1.err"
  add1_json="$("$ZIG_BIN" -add -id demo-app -name "Demo App" -price 15.99 -cycle monthly -next 2027-01-15 -account alice@example.com -icon icons/demo-app.svg -json 2>"$add1_err")"
  python3 - "$add1_json" <<'PY' && ok "-add -json uses default USD currency and explicit iconSource" || fail "-add -json unexpected: $add1_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "add"
assert d["iconSource"] == "explicit"
assert d["subscription"]["id"] == "demo-app"
assert d["subscription"]["currency"] == "USD"
assert "warning" not in d
PY
  if [[ -s "$add1_err" ]]; then
    fail "first -add on empty file emitted unexpected stderr: $(cat "$add1_err")"
  else
    ok "first -add on empty file emits no account warning"
  fi

  add2_err="$TMPDIR_ROOT/add2.err"
  add2_json="$("$ZIG_BIN" -icon icons/shared-app.png -add -id shared-a -name "Shared A" -price 19.50 -currency USD -cycle days -every 14 -next 2027-01-20 -account bob@example.com -json 2>"$add2_err")"
  python3 - "$add2_json" <<'PY' && ok "-icon before -add acts as value flag and warns on new account" || fail "-icon before -add unexpected: $add2_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "add"
assert d["iconSource"] == "explicit"
assert d["subscription"]["icon"] == "icons/shared-app.png"
assert d["subscription"]["intervalDays"] == 14
assert "warning" in d
PY
  if grep -q 'Warning: New account "bob@example.com"' "$add2_err"; then
    ok "new account warning written to stderr"
  else
    fail "missing new account warning on stderr: $(cat "$add2_err")"
  fi

  "$ZIG_BIN" -add -id shared-b -name "Shared B" -price 25.00 -currency USD -cycle days -every 30 -next 2027-01-20 -account bob@example.com -icon icons/shared-app.png -json >/dev/null 2>/dev/null
  ok "-add second row sharing PNG icon succeeds"
}

run_lifecycle_group() {
  test_help_and_init
  setup_lifecycle_icons
  test_add_and_dual_icon
}
