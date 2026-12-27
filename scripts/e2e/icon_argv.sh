# Group 7c: curl argv invariants, domain normalization, loopback preservation, and baseline parity.

write_curl_shim() {
  local shim_dir="$1"
  mkdir -p "$shim_dir"
  cat > "$shim_dir/curl" <<'PY'
#!/usr/bin/env python3
import json, os, sys
with open(os.environ["CURL_SHIM_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps(sys.argv) + "\n")
if sys.argv[-1] == "https://www.google.com/s2/favicons?domain=nonexistent-invalid-domain-9f8e7d6c.invalid&sz=256":
    out = sys.argv[sys.argv.index("-o") + 1]
    with open(out, "wb") as f:
        f.write(b"globe")
    sys.exit(0)
sys.exit(22)
PY
  chmod +x "$shim_dir/curl"
}

run_with_curl_shim() {
  local shim_dir="$1" log_file="$2" data_file="$3" id="$4" domain="$5"
  : > "$log_file"
  CURL_SHIM_LOG="$log_file" PATH="$shim_dir:$PATH" \
    "$ZIG_BIN" -icon -id "$id" -domain "$domain" -data "$data_file" -json >/dev/null
}

test_argv_non_loopback() {
  local shim_dir="$1" data_file="$2" argv_dir="$3"
  local log_file="$argv_dir/nonloop.jsonl"
  run_with_curl_shim "$shim_dir" "$log_file" "$data_file" "norm-app" "HTTP://EXAMPLE.COM:8080/some/path?q=1"
  python3 - "$log_file" <<'PY' && ok "non-loopback http:// normalized to https://example.com/ with curl argv invariants" || fail "non-loopback argv check failed: $(cat "$log_file")"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
assert len(calls) >= 2, f"expected tier 1 + tier 2 curl calls, got {calls}"
for argv in calls:
    assert len(argv) > 2 and argv[1] == "-q", f"argv[1] must be -q: {argv}"
    assert "-g" in argv, f"-g missing: {argv}"
    assert "--compressed" not in argv, f"--compressed forbidden: {argv}"
urls = [argv[-1] for argv in calls]
assert urls[0] == "https://example.com/", f"expected Tier 1 https://example.com/, got {urls[0]}"
s2 = "https://www.google.com/s2/favicons?domain=example.com&sz=256"
assert s2 in urls, f"expected Tier 2 Google S2 URL {s2}, got {urls}"
PY
}

test_argv_loopback() {
  local shim_dir="$1" data_file="$2" argv_dir="$3"
  local label domain expected slug log_file
  local cases=(
    "127.0.0.1|http://127.0.0.1:8080/path|http://127.0.0.1:8080/|lb-ip"
    "LOCALHOST|http://LOCALHOST:8080|http://localhost:8080/|lb-host"
    "ipv6|http://[::1]:8080/path|http://[::1]:8080/|lb-v6"
  )
  for entry in "${cases[@]}"; do
    IFS='|' read -r label domain expected slug <<< "$entry"
    log_file="$argv_dir/${slug}.jsonl"
    run_with_curl_shim "$shim_dir" "$log_file" "$data_file" "$slug" "$domain"
    python3 - "$log_file" "$expected" <<'PY' && ok "loopback $label preserves $expected and skips Google S2" || fail "loopback $label check failed: $(cat "$log_file")"
import json, sys
expected = sys.argv[2]
calls = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
assert calls, "expected at least one curl call"
for argv in calls:
    assert len(argv) > 2 and argv[1] == "-q", f"argv[1] must be -q: {argv}"
    assert "-g" in argv, f"-g missing: {argv}"
    assert "--compressed" not in argv, f"--compressed forbidden: {argv}"
urls = [argv[-1] for argv in calls]
assert urls[0] == expected, f"expected first URL {expected}, got {urls[0]}"
assert not any("google.com/s2/favicons" in u for u in urls), f"Google S2 must be skipped for loopback: {urls}"
PY
  done
}

test_baseline_icon_parity() {
  local argv_dir="$1"
  local old_bin="/workspace/subwatch-slim-baseline/subwatch-old"
  if [[ ! -x "$old_bin" ]]; then
    return 0
  fi
  local zdir="$argv_dir/cmp-zig" odir="$argv_dir/cmp-old" zout oout
  mkdir -p "$zdir" "$odir"
  printf '[{"id":"cmp-app","name":"Cmp App","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"}]\n' > "$zdir/subscriptions.json"
  cp "$zdir/subscriptions.json" "$odir/subscriptions.json"
  zout="$("$ZIG_BIN" -icon -id cmp-app -domain http://nonexistent-subwatch-e2e.invalid -data "$zdir/subscriptions.json" -json)"
  oout="$("$old_bin" -icon -id cmp-app -domain http://nonexistent-subwatch-e2e.invalid -data "$odir/subscriptions.json" -json)"
  python3 - "$zout" "$oout" "$zdir/icons/cmp-app.svg" "$odir/icons/cmp-app.svg" <<'PY' && ok "subwatch matches subwatch-old on nonexistent http:// domain" || fail "baseline parity mismatch: zig=$zout old=$oout"
import json, sys
dz, do = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert dz["source"] == "letter" and do["source"] == "letter", (dz, do)
assert dz["icon"] == do["icon"], (dz, do)
assert open(sys.argv[3], "rb").read() == open(sys.argv[4], "rb").read(), "SVG bytes differ"
PY
}

run_icon_argv_group() {
  local argv_dir="$TMPDIR_ROOT/icon-argv"
  local shim_dir="$argv_dir/shim"
  local data_file="$argv_dir/data/subscriptions.json"
  mkdir -p "$argv_dir/data"
  cat > "$data_file" <<'JSON'
[
  {"id":"norm-app","name":"Norm App","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"},
  {"id":"lb-ip","name":"LB IP","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"},
  {"id":"lb-host","name":"LB Host","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"},
  {"id":"lb-v6","name":"LB V6","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"}
]
JSON
  write_curl_shim "$shim_dir"
  test_argv_non_loopback "$shim_dir" "$data_file" "$argv_dir"
  test_argv_loopback "$shim_dir" "$data_file" "$argv_dir"
  test_baseline_icon_parity "$argv_dir"
}
