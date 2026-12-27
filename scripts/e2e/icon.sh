# Group 7: Offline curl icon fetching, letter-tile fallback, and missing-curl handling.

ICON_SERVER_PIDS=()

cleanup_icon_servers() {
  local pid
  for pid in "${ICON_SERVER_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
  done
  ICON_SERVER_PIDS=()
}

wait_for_port_file() {
  local port_file="$1" pid="$2" i
  for i in $(seq 1 50); do
    if [[ -s "$port_file" ]]; then ICON_SERVER_PORT="$(cat "$port_file")"; return 0; fi
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.05
  done
  return 1
}

write_icon_server_script() {
  cat > "$1" <<'PY'
import functools, http.server, os, sys

class Quiet404Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_error(404)
    def do_HEAD(self): self.send_error(404)
    def log_message(self, fmt, *args): pass

class QuietFileHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args): pass

mode, port_file = sys.argv[1], sys.argv[2]
handler = Quiet404Handler if mode == "404" else functools.partial(QuietFileHandler, directory=mode)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
srv.daemon_threads = True
tmp = port_file + ".tmp"
with open(tmp, "w", encoding="utf-8") as f: f.write(str(srv.server_address[1]))
os.replace(tmp, port_file)
srv.serve_forever()
PY
}

setup_icon_fixtures() {
  local icon_dir="$1"
  mkdir -p "$icon_dir/webroot/brand" "$icon_dir/data" "$icon_dir/nocurl" "$icon_dir/no-curl"
  printf '<!DOCTYPE html><html><head><link rel="icon" type="image/png" href="/brand/logo.png"></head><body>Icon</body></html>\n' > "$icon_dir/webroot/index.html"
  python3 - "$icon_dir/webroot/brand/logo.png" <<'PY'
import struct, sys, zlib
w, h = 64, 64
raw = b"".join(b"\x00" + b"\x00\x71\xe3\xff" * w for _ in range(h))
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f: f.write(png)
PY
  write_icon_server_script "$icon_dir/server.py"
  printf '[]\n' > "$icon_dir/data/subscriptions.json"
  printf '[]\n' > "$icon_dir/nocurl/subscriptions.json"
}

start_icon_http_server() {
  local script="$1" mode="$2" port_file="$3" pid
  python3 -u "$script" "$mode" "$port_file" >/dev/null 2>&1 &
  pid=$!
  ICON_SERVER_PIDS+=("$pid")
  wait_for_port_file "$port_file" "$pid"
}

test_icon_site_fetch() {
  local data_file="$1" icons_dir="$2" site_port="$3"
  local add_json refresh_json
  add_json="$("$ZIG_BIN" -add -id site-app -name "Site App" -price 9.99 -currency USD -cycle monthly -next 2026-06-01 -account test@example.com -domain "http://127.0.0.1:$site_port" -data "$data_file" -json)"
  python3 - "$add_json" "$icons_dir/site-app.png" <<'PY' && ok "-add -domain http://127.0.0.1 fetches PNG icon via curl" || fail "-add -domain site fetch unexpected: $add_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["iconSource"] == "site", f"expected iconSource=site, got {d}"
assert d["subscription"]["icon"] == "icons/site-app.png", f"unexpected icon: {d}"
with open(sys.argv[2], "rb") as f:
    assert f.read(8) == b"\x89PNG\r\n\x1a\n", "saved icon lacks PNG magic header"
PY

  refresh_json="$("$ZIG_BIN" -icon -id site-app -domain "http://127.0.0.1:$site_port" -data "$data_file" -json)"
  python3 - "$refresh_json" "$icons_dir/site-app.png" <<'PY' && ok "-icon -domain http://127.0.0.1 refreshes PNG icon via curl" || fail "-icon -domain site refresh unexpected: $refresh_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["source"] == "site", f"expected source=site, got {d}"
assert d["icon"] == "icons/site-app.png", f"unexpected icon: {d}"
assert d["updatedData"] is True, f"expected updatedData=true, got {d}"
with open(sys.argv[2], "rb") as f:
    assert f.read(8) == b"\x89PNG\r\n\x1a\n", "refreshed icon lacks PNG magic header"
PY
}

test_icon_letter_fallback() {
  local data_file="$1" icons_dir="$2" empty_port="$3"
  local fb_json
  fb_json="$("$ZIG_BIN" -icon -id site-app -domain "http://127.0.0.1:$empty_port" -data "$data_file" -json)"
  python3 - "$fb_json" "$icons_dir/site-app.svg" <<'PY' && ok "-icon 404 server falls back to SVG letter tile" || fail "-icon letter fallback unexpected: $fb_json"
import json, sys
d = json.loads(sys.argv[1])
assert d["source"] == "letter", f"expected source=letter, got {d}"
assert d["icon"] == "icons/site-app.svg", f"unexpected icon: {d}"
assert d["updatedData"] is True, f"expected updatedData=true, got {d}"
with open(sys.argv[2], "r", encoding="utf-8") as f:
    svg = f.read()
assert "<svg" in svg and "</svg>" in svg, "invalid SVG letter tile"
PY
  if [[ ! -e "$icons_dir/site-app.png" ]]; then
    ok "-icon letter fallback removes stale sibling .png"
  else
    fail "-icon letter fallback left stale sibling $icons_dir/site-app.png"
  fi
}

test_icon_missing_curl() {
  local nc_data="$1" empty_path="$2"
  local out="$TMPDIR_ROOT/nc.out" err="$TMPDIR_ROOT/nc.err" rc before after

  set +e
  PATH="$empty_path" "$ZIG_BIN" -add -id nocurl-app -name "NoCurl App" -price 5 -cycle monthly -next 2026-06-01 -account test@example.com -data "$nc_data" -json >"$out" 2>"$err"
  rc=$?
  set -e
  assert_eq "-add without curl exits 0" "0" "$rc"
  python3 - "$out" "$err" "$nc_data" <<'PY' && ok "-add without curl saves iconSource=none and warns about curl" || fail "-add without curl unexpected: $(cat "$out") stderr=$(cat "$err")"
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
err = open(sys.argv[2], encoding="utf-8").read()
rows = json.load(open(sys.argv[3], encoding="utf-8"))
assert d["iconSource"] == "none", f"expected none, got {d}"
assert d["subscription"].get("icon", "") == "", f"expected empty icon, got {d}"
assert "curl" in d.get("warning", "").lower(), f"missing curl warning in JSON: {d}"
assert "curl" in err.lower(), f"missing curl warning in stderr: {err}"
assert any(r["id"] == "nocurl-app" and r.get("icon", "") == "" for r in rows), f"saved row mismatch: {rows}"
PY

  before="$(sha256sum "$nc_data" | awk '{print $1}')"
  set +e
  PATH="$empty_path" "$ZIG_BIN" -icon -id nocurl-app -domain example.com -data "$nc_data" >"$out" 2>"$err"
  rc=$?
  set -e
  assert_eq "-icon without curl exits 1" "1" "$rc"
  assert_contains "-icon without curl mentions curl" "$(cat "$err")" "curl"
  assert_contains "-icon without curl mentions icons/" "$(cat "$err")" "icons/"
  assert_contains "-icon without curl mentions -icon" "$(cat "$err")" "-icon"
  after="$(sha256sum "$nc_data" | awk '{print $1}')"
  assert_eq "-icon without curl preserves subscriptions.json" "$before" "$after"

  set +e
  PATH="$empty_path" "$ZIG_BIN" -add -id explicit-nocurl -name "Explicit App" -price 5 -cycle monthly -next 2026-06-01 -account test@example.com -icon "" -data "$nc_data" -json >"$out" 2>"$err"
  rc=$?
  set -e
  assert_eq "-add -icon \"\" without curl exits 0" "0" "$rc"
  python3 - "$out" "$err" <<'PY' && ok "-add -icon \"\" without curl emits no warning and uses explicit" || fail "-add -icon \"\" without curl unexpected: $(cat "$out") stderr=$(cat "$err")"
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
err = open(sys.argv[2], encoding="utf-8").read()
assert d["iconSource"] == "explicit", f"expected explicit, got {d}"
assert d["subscription"].get("icon", "") == "", f"expected empty icon, got {d}"
assert "warning" not in d and "warnings" not in d, f"unexpected warning: {d}"
assert err == "", f"unexpected stderr: {err}"
PY
}

run_icon_group() {
  local icon_dir="$TMPDIR_ROOT/icon-test"
  local site_port empty_port
  ICON_SERVER_PORT=""
  setup_icon_fixtures "$icon_dir"
  if ! start_icon_http_server "$icon_dir/server.py" "$icon_dir/webroot" "$icon_dir/site.port"; then
    fail "failed to start local icon HTTP server"
    cleanup_icon_servers
    return
  fi
  site_port="$ICON_SERVER_PORT"
  if ! start_icon_http_server "$icon_dir/server.py" "404" "$icon_dir/empty.port"; then
    fail "failed to start local 404 HTTP server"
    cleanup_icon_servers
    return
  fi
  empty_port="$ICON_SERVER_PORT"
  test_icon_site_fetch "$icon_dir/data/subscriptions.json" "$icon_dir/data/icons" "$site_port"
  test_icon_letter_fallback "$icon_dir/data/subscriptions.json" "$icon_dir/data/icons" "$empty_port"
  test_icon_missing_curl "$icon_dir/nocurl/subscriptions.json" "$icon_dir/no-curl"
  cleanup_icon_servers
}
