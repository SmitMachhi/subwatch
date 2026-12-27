# Group 3: CLI/flag validation, schema errors, config.json errors, preservation.

test_flag_errors() {
  assert_error "unknown single-dash flag" -bogus
  assert_error "unknown double-dash flag" --list
  assert_error "unknown double-dash=val flag" --month=2027-01
  assert_error "unexpected bareword argument" bareword
  assert_error "duplicate value flag" -list -month 2027-01 -month 2027-02
  assert_error "duplicate bool flag" -list -json -json
  assert_error "missing action"
  assert_error "multiple actions" -list -due
  assert_error "duplicate action" -list -list
  assert_error "disallowed -data with -h" -h -data "$DATA_FILE"
  assert_error "disallowed -json with -shot" -shot -json
  assert_error "disallowed -json with -html" -html -json
  assert_error "disallowed -today with -list" -list -today 2027-01-01
  assert_error "missing value for -month" -list -month
  assert_error "flag consumed where value expected (-month -json)" -list -month -json
  assert_error "flag consumed where value expected (-icon -name)" -add -id a -icon -name Foo
}

test_value_errors() {
  assert_error "invalid -id leading hyphen" -add -id -bad -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -id path traversal" -add -id "../escape" -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -id dot" -add -id "bad.id" -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "empty -name" -add -id ok-name -name "   " -price 5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "negative -price" -add -id bad-p1 -name "Bad" -price -5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "alpha -price" -add -id bad-p2 -name "Bad" -price abc -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "trailing-dot -price" -add -id bad-p3 -name "Bad" -price 12. -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "leading-dot -price" -add -id bad-p4 -name "Bad" -price .5 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "scientific -price" -add -id bad-p5 -name "Bad" -price 1e3 -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -every zero" -add -id bad-e1 -name "Bad" -price 5 -cycle days -every 0 -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -every leading zero" -add -id bad-e2 -name "Bad" -price 5 -cycle days -every 07 -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -cycle" -add -id bad-cy -name "Bad" -price 5 -cycle quarterly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -currency short" -add -id bad-cu -name "Bad" -price 5 -currency EU -cycle monthly -next 2027-01-10 -account alice@example.com -icon ""
  assert_error "invalid -date Feb 30" -due -date 2027-02-30
  assert_error "invalid -date non-leap Feb 29" -due -date 2027-02-29
  assert_error "invalid -month 13" -list -month 2027-13
  assert_error "invalid -today bad format" -html -today 2027/01/01 -o "$TMPDIR_ROOT/bad.html"
  assert_error "invalid -color word" -add -id bad-col -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -color blue -account alice@example.com -icon ""
  assert_error "invalid -account email" -add -id bad-ac -name "Bad" -price 5 -cycle monthly -next 2027-01-10 -account not-an-email -icon ""
  assert_error "unknown -account on -list" -list -account nobody@example.com
  assert_error "unknown -highlight on -shot" -shot -highlight nonexistent -o "$TMPDIR_ROOT/bad.png"
  assert_error "unknown -id on -set" -set -id nonexistent -price 1.00
  assert_error "unknown -id on -rm" -rm -id nonexistent
  assert_error "unknown -id on -icon" -icon -id nonexistent
  assert_error "whitespace-only -data path" -list -data "   "
}

test_duplicate_and_missing() {
  "$ZIG_BIN" -add -id dup-check -name "Dup" -price 5.00 -currency USD -cycle monthly -next 2027-01-05 -account alice@example.com -icon "" >/dev/null
  assert_error_preserves_file "duplicate id on -add" "$DATA_FILE" \
    -add -id dup-check -name "Dup 2" -price 6.00 -currency USD -cycle monthly -next 2027-01-06 -account alice@example.com -icon ""
  assert_error_preserves_file "case-insensitive duplicate id on -add" "$DATA_FILE" \
    -add -id DUP-CHECK -name "Dup 3" -price 6.00 -currency USD -cycle monthly -next 2027-01-06 -account alice@example.com -icon ""
  assert_error "missing data file" -list -data "$TMPDIR_ROOT/does-not-exist.json"
}

check_bad_schema() {
  local schema_dir="$1" label="$2" payload="$3" expected="$4"
  local f="$schema_dir/bad.json" before after
  printf '%s' "$payload" > "$f"
  before="$(sha256sum "$f" | awk '{print $1}')"
  assert_error_contains "schema: $label" "$expected" -list -data "$f"
  after="$(sha256sum "$f" | awk '{print $1}')"
  if [[ "$before" != "$after" ]]; then
    fail "schema: $label modified file"
  fi
}

test_schema_errors() {
  local d="$TMPDIR_ROOT/schema"
  mkdir -p "$d"
  check_bad_schema "$d" "malformed JSON" "{bad" "JSON"
  check_bad_schema "$d" "object instead of array" '{}' "JSON array"
  check_bad_schema "$d" "non-object element" '[123]' "expected an object"
  check_bad_schema "$d" "case-insensitive dup id" '[{"id":"app","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01"},{"id":"APP","name":"B","price":2,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01"}]' "Duplicate subscription id"
  check_bad_schema "$d" "uppercase cycle" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"Monthly","nextCharge":"2027-01-01"}]' "cycle must be one of"
  check_bad_schema "$d" "negative price" '[{"id":"a1","name":"A","price":-1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01"}]' "non-negative"
  check_bad_schema "$d" "lowercase currency" '[{"id":"a1","name":"A","price":1,"currency":"usd","cycle":"monthly","nextCharge":"2027-01-01"}]' "currency"
  check_bad_schema "$d" "non-integer intervalDays" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"days","intervalDays":3.5,"nextCharge":"2027-01-01"}]' "intervalDays"
  check_bad_schema "$d" "null intervalDays on monthly" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","intervalDays":null,"nextCharge":"2027-01-01"}]' "intervalDays"
  check_bad_schema "$d" "missing intervalDays on days" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"days","nextCharge":"2027-01-01"}]' "intervalDays"
  check_bad_schema "$d" "extra intervalDays on weekly" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"weekly","intervalDays":7,"nextCharge":"2027-01-01"}]' "intervalDays"
  check_bad_schema "$d" "non-leap Feb 29 nextCharge" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-02-29"}]' "YYYY-MM-DD"
  check_bad_schema "$d" "non-string icon" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01","icon":42}]' "icon must be a string"
  check_bad_schema "$d" "invalid hex color" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01","color":"#12"}]' "hex color"
  check_bad_schema "$d" "invalid account email" '[{"id":"a1","name":"A","price":1,"currency":"USD","cycle":"monthly","nextCharge":"2027-01-01","account":"bad"}]' "account must be an email"
}

test_config_errors() {
  local cfg_dir="$TMPDIR_ROOT/badcfg"
  mkdir -p "$cfg_dir"
  printf '[]\n' > "$cfg_dir/subscriptions.json"
  printf '{"currency":"eur"}\n' > "$cfg_dir/config.json"
  assert_error "config.json invalid lowercase currency" -list -data "$cfg_dir/subscriptions.json"
  printf '[]\n' > "$cfg_dir/config.json"
  assert_error "config.json array instead of object" -list -data "$cfg_dir/subscriptions.json"
  printf '{bad' > "$cfg_dir/config.json"
  assert_error "config.json malformed JSON" -list -data "$cfg_dir/subscriptions.json"
}

test_remind_errors() {
  local cfg_dir="$TMPDIR_ROOT/badcfg-remind"
  mkdir -p "$cfg_dir"
  printf '[]\n' > "$cfg_dir/subscriptions.json"

  assert_error "invalid -remind negative" -due -remind -1
  assert_error "invalid -remind > 365" -due -remind 366
  assert_error "invalid -remind float" -due -remind 1.5
  assert_error "invalid -remind non-numeric" -due -remind abc
  assert_error "invalid -remind empty middle item" -due -remind 1,,2
  assert_error "invalid -remind trailing comma" -due -remind 1,
  assert_error "invalid -remind leading comma" -due -remind ,1
  assert_error "invalid -remind lone comma" -due -remind ,
  assert_error "disallowed -remind with -list" -list -remind 0
  assert_error "disallowed -remind with -html" -html -remind 0
  assert_error "disallowed -remind with -shot" -shot -remind 0

  printf '{"remind":"0,1"}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind non-array" -due -data "$cfg_dir/subscriptions.json"
  printf '{"remind":[-1]}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind negative" -due -data "$cfg_dir/subscriptions.json"
  printf '{"remind":[366]}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind > 365" -due -data "$cfg_dir/subscriptions.json"
  printf '{"remind":[1.5]}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind float" -due -data "$cfg_dir/subscriptions.json"
  printf '{"remind":["1"]}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind string element" -due -data "$cfg_dir/subscriptions.json"
  printf '{"remind":[true]}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind bool element" -due -data "$cfg_dir/subscriptions.json"
  printf '{"remind":[null]}\n' > "$cfg_dir/config.json"
  assert_error "config.json remind null element" -due -data "$cfg_dir/subscriptions.json"
}

run_validation_group() {
  test_flag_errors
  test_value_errors
  test_duplicate_and_missing
  test_schema_errors
  test_config_errors
  test_remind_errors
}
