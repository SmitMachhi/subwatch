# Group 7b: Offline icon hardening tests (gzip bomb, oversized body, glob literal, .curlrc -q).

start_hardening_server() {
  local script="$1" mode="$2" port_file="$3" log_file="$4" pid
  : > "$log_file"
  python3 -u "$script" "$mode" "$port_file" "$log_file" >/dev/null 2>&1 &
  pid=$!
  ICON_SERVER_PIDS+=("$pid")
  wait_for_port_file "$port_file" "$pid"
}

assert_no_curl_tmp_leaks() {
  local label="$1" tmp_dir="$2" leaked
  leaked="$(find "$tmp_dir" -maxdepth 1 -name 'subwatch-curl-*' 2>/dev/null | wc -l | tr -d ' ')"
  assert_eq "$label leaves zero subwatch-curl-* temp files" "0" "$leaked"
}

test_icon_gzip_bomb() {
  local script="$1" data_file="$2" hard_dir="$3" tmp_dir="$4"
  local port log_file out
  log_file="$hard_dir/bomb.jsonl"
  start_hardening_server "$script" "bomb" "$hard_dir/bomb.port" "$log_file" || { fail "failed to start bomb server"; return; }
  port="$ICON_SERVER_PORT"
  out="$(TMPDIR="$tmp_dir" "$ZIG_BIN" -icon -id bomb-app -domain "http://127.0.0.1:$port" -data "$data_file" -json)"
  python3 - "$out" "$log_file" <<'PY' && ok "gzip bomb rejected and no gzip Accept-Encoding sent" || fail "gzip bomb check failed: $out"
import json, sys
d = json.loads(sys.argv[1])
assert d["source"] == "letter", f"expected letter, got {d}"
reqs = [json.loads(l) for l in open(sys.argv[2], encoding="utf-8") if l.strip()]
assert any(r["path"] == "/bomb.png" for r in reqs), f"expected /bomb.png request, got {reqs}"
for r in reqs:
    ae = r["headers"].get("accept-encoding", "").lower()
    assert "gzip" not in ae, f"unexpected gzip in Accept-Encoding: {r}"
PY
  assert_no_curl_tmp_leaks "gzip bomb" "$tmp_dir"
}

test_icon_oversized() {
  local script="$1" data_file="$2" hard_dir="$3" tmp_dir="$4"
  local port log_file out
  log_file="$hard_dir/huge.jsonl"
  start_hardening_server "$script" "huge" "$hard_dir/huge.port" "$log_file" || { fail "failed to start huge server"; return; }
  port="$ICON_SERVER_PORT"
  out="$(TMPDIR="$tmp_dir" "$ZIG_BIN" -icon -id huge-app -domain "http://127.0.0.1:$port" -data "$data_file" -json)"
  python3 - "$out" "$log_file" <<'PY' && ok "oversized >5 MiB icon rejected" || fail "oversized icon check failed: $out"
import json, sys
d = json.loads(sys.argv[1])
assert d["source"] == "letter", f"expected letter, got {d}"
reqs = [json.loads(l) for l in open(sys.argv[2], encoding="utf-8") if l.strip()]
assert any(r["path"] == "/huge.png" for r in reqs), f"expected /huge.png request, got {reqs}"
PY
  assert_no_curl_tmp_leaks "oversized icon" "$tmp_dir"
}

test_icon_glob_literal() {
  local script="$1" data_file="$2" icons_dir="$3" hard_dir="$4"
  local port log_file out
  log_file="$hard_dir/glob.jsonl"
  start_hardening_server "$script" "glob" "$hard_dir/glob.port" "$log_file" || { fail "failed to start glob server"; return; }
  port="$ICON_SERVER_PORT"
  out="$("$ZIG_BIN" -icon -id glob-app -domain "http://127.0.0.1:$port" -data "$data_file" -json)"
  python3 - "$out" "$icons_dir/glob-app.png" "$log_file" <<'PY' && ok "glob chars in <link href> cause exactly one literal request" || fail "glob literal check failed: $out"
import json, sys
d = json.loads(sys.argv[1])
assert d["source"] == "site", f"expected site, got {d}"
assert open(sys.argv[2], "rb").read(8) == b"\x89PNG\r\n\x1a\n", "invalid PNG"
reqs = [json.loads(l)["path"] for l in open(sys.argv[3], encoding="utf-8") if l.strip()]
matches = [p for p in reqs if p == "/icon[1-3]{a,b}.png"]
assert len(matches) == 1, f"expected 1 literal glob request, got {reqs}"
icon_reqs = [p for p in reqs if p.startswith("/icon")]
assert icon_reqs == ["/icon[1-3]{a,b}.png"], f"unexpected glob-expanded requests: {icon_reqs}"
PY
}

test_icon_curlrc_ignored() {
  local script="$1" data_file="$2" hard_dir="$3"
  local port log_file curlhome="$hard_dir/curlhome" out
  mkdir -p "$curlhome"
  printf 'header = "X-Curlrc-Poison: 1"\nwrite-out = "POISON"\n' > "$curlhome/.curlrc"
  log_file="$hard_dir/curlrc.jsonl"
  start_hardening_server "$script" "site" "$hard_dir/curlrc.port" "$log_file" || { fail "failed to start curlrc server"; return; }
  port="$ICON_SERVER_PORT"
  out="$(CURL_HOME="$curlhome" HOME="$curlhome" "$ZIG_BIN" -icon -id curlrc-app -domain "http://127.0.0.1:$port" -data "$data_file" -json)"
  python3 - "$out" "$log_file" <<'PY' && ok "-q ignores poisoned .curlrc headers and write-out" || fail "curlrc poison check failed: $out"
import json, sys
d = json.loads(sys.argv[1])
assert d["source"] == "site", f"expected site, got {d}"
reqs = [json.loads(l) for l in open(sys.argv[2], encoding="utf-8") if l.strip()]
assert reqs, "expected HTTP requests to be logged"
for r in reqs:
    assert "x-curlrc-poison" not in r["headers"], f"poison header leaked: {r}"
PY
}

run_icon_hardening_group() {
  local hard_dir="$TMPDIR_ROOT/icon-hardening"
  local data_file="$hard_dir/data/subscriptions.json"
  local icons_dir="$hard_dir/data/icons"
  local tmp_dir="$hard_dir/tmp"
  local script="$SCRIPT_DIR/e2e/icon_hardening_server.py"
  mkdir -p "$hard_dir/data" "$tmp_dir"
  cat > "$data_file" <<'JSON'
[
  {"id":"bomb-app","name":"Bomb App","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"},
  {"id":"huge-app","name":"Huge App","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"},
  {"id":"glob-app","name":"Glob App","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"},
  {"id":"curlrc-app","name":"Curlrc App","price":5,"currency":"USD","cycle":"monthly","nextCharge":"2026-06-01","account":"a@b.c"}
]
JSON
  test_icon_gzip_bomb "$script" "$data_file" "$hard_dir" "$tmp_dir"
  test_icon_oversized "$script" "$data_file" "$hard_dir" "$tmp_dir"
  test_icon_glob_literal "$script" "$data_file" "$icons_dir" "$hard_dir"
  test_icon_curlrc_ignored "$script" "$data_file" "$hard_dir"
  cleanup_icon_servers
}
