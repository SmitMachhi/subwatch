# Shared E2E assertion helpers. Expects ZIG_BIN, TMPDIR_ROOT, PASS, FAIL.

ok() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    ok "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    ok "$label"
  else
    fail "$label (missing '$needle')"
  fi
}

_run_expect_error() {
  local label="$1" expected_sub="$2"
  shift 2
  local out err rc lines first
  out="$TMPDIR_ROOT/stdout"
  err="$TMPDIR_ROOT/stderr"
  set +e
  "$ZIG_BIN" "$@" >"$out" 2>"$err"
  rc=$?
  set -e
  if [[ $rc -ne 1 ]]; then
    fail "$label (expected exit 1, got $rc; stderr=$(tr '\n' ' ' <"$err"))"
    return
  fi
  lines="$(wc -l <"$err" | tr -d ' ')"
  first="$(head -n 1 "$err")"
  if [[ "$lines" -ne 1 ]]; then
    fail "$label (expected 1 stderr line, got $lines: $(cat "$err"))"
    return
  fi
  if [[ "$first" != Error:\ * ]]; then
    fail "$label (stderr does not start with 'Error: ': $first)"
    return
  fi
  if [[ -n "$expected_sub" && "$first" != *"$expected_sub"* ]]; then
    fail "$label (expected substring '$expected_sub', got '$first')"
    return
  fi
  ok "$label"
}

assert_error() {
  local label="$1"
  shift
  _run_expect_error "$label" "" "$@"
}

assert_error_contains() {
  local label="$1" expected_sub="$2"
  shift 2
  _run_expect_error "$label" "$expected_sub" "$@"
}

assert_error_preserves_file() {
  local label="$1" file_path="$2"
  shift 2
  local before after
  before="$(sha256sum "$file_path" | awk '{print $1}')"
  assert_error "$label" "$@"
  after="$(sha256sum "$file_path" | awk '{print $1}')"
  if [[ "$before" != "$after" ]]; then
    fail "$label modified data file"
  fi
}
